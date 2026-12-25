import AppKit
import Combine
import QuartzCore
import SwiftUI

extension AgentKind {
    /// SF Symbol used for an agent's session row.
    var symbolName: String {
        switch self {
        case .claude, .dockerAgent: "sparkles"
        case .codex: "chevron.left.forwardslash.chevron.right"
        case .gemini: "diamond"
        case .shell: "terminal"
        default: customSymbol ?? "cpu"
        }
    }

    /// Menu icon used in agent pickers. Prefer actual agent brand assets when
    /// available, and fall back to the same SF Symbol used by session rows.
    var menuIcon: NSImage? {
        if let name = badgeImageName, let image = NSImage(named: name) {
            image.isTemplate = true
            image.size = NSSize(width: 16, height: 16)
            return image
        }
        return NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)
    }
}

/// NSTableView subclass that delegates context-menu and key handling back to
/// the `SidebarListController`.
final class SidebarTableView: NSTableView {
    var menuProvider: ((Int) -> NSMenu?)?
    var onDeleteKey: (() -> Void)?
    var onReturnKey: (() -> Void)?
    /// ← / → (true): collapse / expand; false = not handled.
    var onArrow: ((Bool) -> Bool)?
    /// Its window came to the front, or went behind another.
    var onKeyChange: (() -> Void)?
    private var keyObservers: [NSObjectProtocol] = []

    // The selection is drawn muted when the window isn't key or the list isn't
    // focused (like native lists): redraw rows when either changes.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        keyObservers.forEach(NotificationCenter.default.removeObserver)
        keyObservers = []
        guard let window else { return }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            keyObservers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.redrawRows(); self?.onKeyChange?() }
            })
        }
    }
    override func becomeFirstResponder() -> Bool { defer { redrawRows() }; return super.becomeFirstResponder() }
    override func resignFirstResponder() -> Bool { defer { redrawRows() }; return super.resignFirstResponder() }
    private func redrawRows() {
        enumerateAvailableRowViews { row, _ in row.needsDisplay = true }
    }

    /// Cells are as wide as their rows (AppKit insets them 6 pt): what they
    /// draw lines up with the fill and the line the row draws.
    override func frameOfCell(atColumn column: Int, row: Int) -> NSRect {
        let cell = super.frameOfCell(atColumn: column, row: row)
        return cell.isEmpty ? cell : NSRect(x: bounds.minX, y: cell.minY, width: bounds.width, height: cell.height)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let row = self.row(at: convert(event.locationInWindow, from: nil))
        return menuProvider?(row)
    }

    override func keyDown(with event: NSEvent) {
        // Delete / Backspace closes the selected session.
        if event.keyCode == 51 || event.keyCode == 117 {
            onDeleteKey?()
            return
        }
        if (event.keyCode == 123 || event.keyCode == 124), event.modifierFlags.intersection([.command, .option, .control]).isEmpty,
           onArrow?(event.keyCode == 124) == true { return }
        // Return renames (Finder's convention).
        if event.keyCode == 36, event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty {
            onReturnKey?()
            return
        }
        super.keyDown(with: event)
    }
}

/// The sidebar: the accounts down its edge (`AccountRail`: each Claude account
/// in each place, `AgentPlace`), and beside them the picked one's chats —
/// its heading, a +, the search field, then this folder's chats where you put
/// them (or by activity, `SidebarSorting`; forks under their source). A session's name folds over what's under it: its Chat, its
/// canvases and browsers, Files. What's open is bold, one row is filled (where
/// you are), and the line they hang from has a dot where something changed
/// since you were there, a spinner where the agent is at work. Searching lists
/// every account's. What a row says is `SessionRowStatus`; the views are in
/// SidebarRows.swift.
/// Mutations route through `WorkspaceController`; the view reloads on changes.
@MainActor
final class SidebarListController: NSViewController {
    private let controller: WorkspaceController
    private let outline = SidebarTableView()
    /// A session's icon and color, being picked.
    private var lookPopover: NSPopover?
    private var cancellables: Set<AnyCancellable> = []
    private var reloading = false
    private var settingSelection = false

    /// Sessions in display order, after the search filter. Table rows map
    /// through `rows`, which also holds each open session's subagent and
    /// workflow rows, so an index here is not a row index: use `row(of:)` /
    /// `sessionID(atRow:)`.
    private(set) var displayedSessionIDs: [UUID] = []
    /// The displayed forks listed under their group's top session (shown
    /// too): they're the indented rows (`SessionOrder`).
    private(set) var nestedForkIDs: Set<UUID> = []

    /// What each row shows: a session, its one subagents row (the count of
    /// its subagents, workflows and background tasks), or — opened from that
    /// row — one of its subagents or workflows.
    enum Row: Equatable, Identifiable {
        case session(UUID), summary(UUID), subagent(SubagentInfo), workflow(UUID, WorkflowRun)
        /// The chat itself, first under its session's name.
        case chat(UUID)
        /// One of its canvases: beside it or not.
        case canvas(UUID, CanvasSummary)
        /// One of its browsers, the same way.
        case browser(UUID, BrowserSummary)
        /// "Show 4 more" of them (0: "Show fewer").
        case moreCanvases(UUID, hidden: Int)
        /// The Files pane, beside whichever chat is open.
        case files(UUID)
        /// Searching several accounts: whose matches follow.
        case account(AgentPlace)

        /// Which row it is, whatever it shows now (a subagent's state, a run's progress).
        enum ID: Hashable {
            case session(UUID), summary(UUID), subagent(UUID, String), workflow(UUID, String), files(UUID), chat(UUID)
            case account(AgentPlace), canvas(UUID, CanvasRef), moreCanvases(UUID), browser(UUID, UUID)
        }
        var id: ID {
            switch self {
            case .session(let id): .session(id)
            case .summary(let id): .summary(id)
            case .subagent(let info): .subagent(info.sessionID, info.id)
            case .workflow(let session, let run): .workflow(session, run.id)
            case .files(let session): .files(session)
            case .chat(let session): .chat(session)
            case .account(let place): .account(place)
            case .canvas(let session, let canvas): .canvas(session, canvas.ref)
            case .moreCanvases(let session, _): .moreCanvases(session)
            case .browser(let session, let browser): .browser(session, browser.id)
            }
        }
        /// A chat under its session's name, one of its apps, or what lists
        /// more of them: a click acts, it isn't picked.
        var isApp: Bool {
            switch self {
            case .chat, .canvas, .browser, .moreCanvases, .files: true
            default: false
            }
        }
        var isHeading: Bool {
            switch self {
            case .account: true
            default: false
            }
        }
        /// The session it is, or sits under (a heading: none).
        var sessionID: UUID? {
            switch self {
            case .session(let id), .summary(let id): id
            case .subagent(let info): info.sessionID
            case .workflow(let session, _), .canvas(let session, _), .moreCanvases(let session, _), .browser(let session, _),
                 .files(let session), .chat(let session): session
            case .account: nil
            }
        }
    }

    /// The list. Not searching: the chats of the account shown (a window is
    /// one folder; others have their own). Searching: every account's matches, each
    /// account named when the folder has several.
    nonisolated static func listedRows(_ accounts: [(place: AgentPlace, sessions: [UUID])], shown: AgentPlace, searching: Bool,
                                       rowsOf: (UUID) -> [Row]) -> [Row] {
        guard searching else {
            return (accounts.first { $0.place == shown }?.sessions ?? []).flatMap(rowsOf)
        }
        return accounts.filter { !$0.sessions.isEmpty }.flatMap { account in
            (accounts.count > 1 ? [.account(account.place)] : []) + account.sessions.flatMap(rowsOf)
        }
    }
    private(set) var rows: [Row] = []
    /// Sessions whose subagent rows the person opened (from the subagents row).
    private var openedParents: Set<UUID> = []
    /// Sessions whose finished subagents and workflows the person asked to
    /// see again (they hide themselves once really done).
    private var revealedFinished: Set<UUID> = []

    func sessionID(atRow row: Int) -> UUID? {
        guard rows.indices.contains(row), case .session(let id) = rows[row] else { return nil }
        return id
    }
    func subagent(atRow row: Int) -> SubagentInfo? {
        guard rows.indices.contains(row), case .subagent(let info) = rows[row] else { return nil }
        return info
    }
    func workflow(atRow row: Int) -> (session: UUID, run: WorkflowRun)? {
        guard rows.indices.contains(row), case .workflow(let session, let run) = rows[row] else { return nil }
        return (session, run)
    }
    /// The session whose subagents row this is.
    func summarySession(atRow row: Int) -> UUID? {
        guard rows.indices.contains(row), case .summary(let id) = rows[row] else { return nil }
        return id
    }
    /// The session a child row (a canvas, the subagents row, a subagent or workflow) sits under; nil for a session row.
    func parentSession(ofRow row: Int) -> UUID? {
        sessionID(atRow: row) == nil && rows.indices.contains(row) ? rows[row].sessionID : nil
    }

    // MARK: A chat's apps (its canvases and browsers, Files)

    /// The chats opened in this window: they stay unfolded, with Files, when
    /// another one is open.
    private var openedChats: Set<UUID> = []
    /// Chats whose canvases the person asked to see all of.
    private var showsAllCanvases: Set<UUID> = []
    /// Canvases listed before "Show more".
    nonisolated static let canvasesListed = 3

    func canvas(atRow row: Int) -> (session: UUID, canvas: CanvasSummary)? {
        guard rows.indices.contains(row), case .canvas(let session, let canvas) = rows[row] else { return nil }
        return (session, canvas)
    }
    /// The session whose chat this row is.
    func chatSession(atRow row: Int) -> UUID? {
        guard rows.indices.contains(row), case .chat(let id) = rows[row] else { return nil }
        return id
    }
    func browser(atRow row: Int) -> (session: UUID, browser: BrowserSummary)? {
        guard rows.indices.contains(row), case .browser(let session, let browser) = rows[row] else { return nil }
        return (session, browser)
    }
    private func moreCanvases(atRow row: Int) -> (session: UUID, hidden: Int)? {
        guard rows.indices.contains(row), case .moreCanvases(let session, let hidden) = rows[row] else { return nil }
        return (session, hidden)
    }

    /// A chat's canvases as rows: the last few changed and any that are open,
    /// then how many more there are.
    nonisolated static func canvasRows(of id: UUID, _ canvases: [CanvasSummary], open: [CanvasRef], all: Bool) -> [Row] {
        let listed = canvases.enumerated().filter { i, canvas in
            all || i < canvasesListed || open.contains { $0.matches(canvas.ref) }
        }.map(\.element)
        let hidden = canvases.count - listed.count
        let more: [Row] = hidden > 0 ? [.moreCanvases(id, hidden: hidden)]
            : all && canvases.count > canvasesListed ? [.moreCanvases(id, hidden: 0)] : []
        return listed.map { .canvas(id, $0) } + more
    }

    /// Whether a session's name hides what's under it. Only the person folds
    /// one; one never opened here, with nothing beside its chat, starts so.
    func isFolded(_ id: UUID) -> Bool {
        guard let session = controller.session(id: id) else { return true }
        return Self.isFolded(session.isFolded, opened: openedChats.contains(id),
                             hasApps: !controller.canvasList(of: session).isEmpty || controller.browsers[id]?.isEmpty == false)
    }
    nonisolated static func isFolded(_ chosen: Bool?, opened: Bool, hasApps: Bool) -> Bool { chosen ?? !(opened || hasApps) }

    /// Its chevron, ← and →.
    func setFolded(_ folded: Bool, of id: UUID) {
        controller.setFolded(id, folded)
        reloadAfterEvent()
    }

    /// What's under a session's name: its chat, canvases and browsers, and Files.
    private func appRows(of id: UUID) -> [Row] {
        guard let session = controller.session(id: id), !isFolded(id) else { return [] }
        return [.chat(id)] + Self.canvasRows(of: id, controller.canvasList(of: session), open: controller.shownCanvases(of: id),
                               all: showsAllCanvases.contains(id))
            + (controller.browsers[id] ?? []).map { .browser(id, $0) } + (openedChats.contains(id) || session.isFolded == false ? [.files(id)] : [])
    }

    /// A chat shows: its apps are listed from now on.
    private func listApps(of id: UUID?) {
        if let id, openedChats.insert(id).inserted { return reloadAfterEvent(revealingShown: true) }
        // Which are up follows the chat that shows.
        Self.afterEvent { [weak self] in self?.refreshApps() }
    }

    /// A chat is on the desk, so its open apps are too.
    private func isUp(_ id: UUID) -> Bool {
        id == shownSession || window?.paneTree?.panes.contains { $0.shownSession == id } == true
    }

    /// An app's row, as it is now (nil: the row isn't one).
    private func app(atRow row: Int) -> SidebarApp? {
        guard rows.indices.contains(row) else { return nil }
        func user(_ id: UUID, _ used: Bool) -> String? { used ? controller.session(id: id)?.agent.displayName ?? "An agent" : nil }
        let tree = window?.paneTree
        var app: SidebarApp, id: UUID
        switch rows[row] {
        case .chat(let session):
            id = session
            let terminal = controller.session(id: id)?.isChat != true, status = status(id)
            app = SidebarApp(kind: .chat(terminal: terminal), title: terminal ? "Terminal" : "Chat")
            app.isOpen = isUp(id)
            app.position = app.isOpen ? tree?.position(ofChat: id) : nil
            app.mark = status.mark(appInUse: appMarks(of: id).contains(.working))
            // (With its status on a line of its own, the name has it.)
            if density == .oneLine { (app.note, app.noteTone) = (brief(id, status), status.tone) }
        case .canvas(let session, let listed):
            id = session
            let canvas = self.canvas(listed, of: id)
            app = SidebarApp(canvas, tint: controller.session(id: id)?.designTint?.color, isOpen: isUp(id) && isOpen(canvas.ref, in: id),
                             user: user(id, isDrawn(canvas.ref)), position: tree?.position(of: canvas.ref, in: id))
            app.mark = mark(of: canvas, in: id)
            if app.mark == .new, let updated = canvas.updated { app.note = SessionRowStatus.ago(updated) }
        case .browser(let session, let listed):
            id = session
            let browser = controller.browsers[id]?.first { $0.id == listed.id } ?? listed
            app = SidebarApp(browser, isOpen: isUp(id) && isOpen(browser.ref, in: id), user: user(id, browser.isWorking),
                             position: tree?.position(of: browser.ref, in: id))
            app.mark = mark(of: browser, in: id)
            if app.mark == .new { app.note = SessionRowStatus.ago(browser.usedAt) }
        case .files(let session):
            id = session
            app = SidebarApp(kind: .files, title: "Files")
            app.isOpen = id == shownSession && window?.isFilesShown == true
            app.position = app.isOpen ? window?.filesPosition : nil
            if let changed = changedFiles[id]?.count, changed > 0 { (app.mark, app.note) = (.new, "\(changed) changed") }
        case .moreCanvases(_, let hidden): return .more(hidden)
        default: return nil
        }
        app.isHere = hereRow == rows[row].id
        app.keepsMapPlace = hasMaps(id)
        if !app.keepsMapPlace { app.position = nil }
        return app
    }

    /// Maps show only while a chat has something open beside it.
    private func hasMaps(_ id: UUID) -> Bool {
        isUp(id) && (!controller.shownCanvases(of: id).isEmpty || id == shownSession && window?.isFilesShown == true)
    }

    // MARK: What changed since you were there

    /// When you were last at a canvas or browser, in this window; before that,
    /// when the window opened.
    private var seen: [Row.ID: Date] = [:]
    private let opened = Date.now
    /// The files each chat's turns changed since you last looked at Files under it.
    private var changedFiles: [UUID: Set<String>] = [:]

    /// A canvas as it is now (a write doesn't always reload the rows).
    private func canvas(_ listed: CanvasSummary, of id: UUID) -> CanvasSummary {
        controller.session(id: id).flatMap { controller.canvasList(of: $0).first { $0.ref == listed.ref } } ?? listed
    }
    private func isDrawn(_ canvas: CanvasRef) -> Bool { controller.drawingCanvases.contains { $0.matches(canvas) } }

    private func mark(of canvas: CanvasSummary, in id: UUID) -> SidebarMark? {
        if isDrawn(canvas.ref) { return .working }
        return SidebarMark.isNew(changed: canvas.updated, seen: seen[.canvas(id, canvas.ref)], since: opened) ? .new : nil
    }
    private func mark(of browser: BrowserSummary, in id: UUID) -> SidebarMark? {
        if browser.isAsking { return .needsYou }
        if browser.isWorking { return .working }
        return SidebarMark.isNew(changed: browser.usedAt, seen: seen[.browser(id, browser.id)], since: opened) ? .new : nil
    }

    /// The marks of everything under a chat but the chat's own.
    private func appMarks(of id: UUID) -> [SidebarMark] {
        guard let session = controller.session(id: id) else { return [] }
        return controller.canvasList(of: session).compactMap { mark(of: $0, in: id) }
            + (controller.browsers[id] ?? []).compactMap { mark(of: $0, in: id) }
            + (changedFiles[id]?.isEmpty == false ? [.new] : [])
    }

    /// How a session's name shows over what's under it.
    private func fold(_ id: UUID) -> SessionCellView.Fold {
        let folded = isFolded(id), status = status(id)
        return .init(isFolded: folded, word: folded ? brief(id, status) : "",
                     mark: folded ? SidebarMark.rolledUp(status, apps: appMarks(of: id)) : nil, isOpen: isUp(id))
    }

    private func brief(_ id: UUID, _ status: SessionRowStatus) -> String {
        status.brief(plan: controller.runtime(id)?.planProgress?.compact, ago: controller.lastActivity(id).map { SessionRowStatus.ago($0) })
    }

    /// The row you're in: the app of the shown chat's that has the focus, else
    /// the chat (folded: its name). None while other rows are picked.
    private var hereRow: Row.ID? {
        guard let id = shownSession, outline.selectedRowIndexes.count <= 1,
              outline.selectedRow < 0 || sessionID(atRow: outline.selectedRow) != nil else { return nil }
        guard !isFolded(id) else { return .session(id) }
        guard let app = window?.paneTree?.focusedApp(of: id) else { return .chat(id) }
        return rows.first {
            switch $0 {
            case .canvas(let session, let canvas): session == id && canvas.ref.matches(app)
            case .browser(let session, let browser): session == id && browser.ref.matches(app)
            default: false
            }
        }?.id ?? .chat(id)
    }
    /// Where you were at the last look: leaving it, you'd seen it.
    private var lastHere: Row.ID?

    /// What you're looking at has been seen, while the window is in front.
    private func markSeen() {
        let here = hereRow
        defer { lastHere = here }
        guard view.window?.isKeyWindow == true else { return }
        for row in [here, lastHere].compactMap({ $0 }) { seen[row] = .now }
        if let id = shownSession, window?.isFilesShown == true { (changedFiles[id], seen[.files(id)]) = (nil, .now) }
    }

    /// A chat's turn ended: its changed files are news. (Its checkpoint is
    /// compared after the turn, so they're counted again a little later.)
    private func turnEnded(_ id: UUID) {
        let ended = Date.now
        noteChangedFiles(of: id)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, (self.seen[.files(id)] ?? .distantPast) < ended else { return }
            self.noteChangedFiles(of: id)
            self.refreshApps()
        }
    }
    private func noteChangedFiles(of id: UUID) {
        guard let changed = window?.paneTree?.filesChangedLastTurn(of: id), !changed.isEmpty else { return }
        changedFiles[id, default: []].formUnion(changed)
    }

    /// The rows under the names as they are now — what's up, where on the desk,
    /// what changed, who's at work on it — and the names over them, in place.
    func refreshApps() {
        guard !reloading, isViewLoaded, outline.numberOfRows == rows.count else { return }
        markSeen()
        defer { refreshRowFills() }
        for row in 0..<outline.numberOfRows {
            if let id = sessionID(atRow: row) {
                let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? SessionCellView
                if let cell, cell.fold != fold(id) { updateSessionRow(id) }
                continue
            }
            guard let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarAppCellView,
                  let app = app(atRow: row), cell.app != app else { continue }
            cell.show(app)
        }
    }

    private func openCanvas(_ canvas: CanvasRef, of id: UUID, alone: Bool) {
        window?.paneTree?.showCanvas(canvas, of: id, alone: alone)
    }

    /// An app's row clicked: it comes up beside its chat, or takes the focus if
    /// it's there. `alone` (⌥): the others go.
    private func appClicked(_ canvas: CanvasRef, of id: UUID, alone: Bool) {
        seen[canvas.browser.map { .browser(id, $0) } ?? .canvas(id, canvas)] = .now
        window?.paneTree?.pickApp(canvas, of: id, alone: alone)
    }

    /// Its ✕, and its menu: beside its chat, or not.
    func setCanvas(_ canvas: CanvasRef, of id: UUID, open: Bool) {
        if open { openCanvas(canvas, of: id, alone: false) } else { controller.closeCanvas(canvas, in: id) }
    }

    private func isOpen(_ canvas: CanvasRef, in id: UUID) -> Bool { controller.shownCanvases(of: id).contains { $0.matches(canvas) } }

    /// An app's row's map: how the chat and its apps, or Files, are arranged.
    private func layoutItems(for row: Row) -> [NSMenuItem] {
        switch row {
        case .canvas(let id, let canvas): window?.paneTree?.layoutMenuItems(for: canvas.ref, of: id) ?? []
        case .browser(let id, let browser): window?.paneTree?.layoutMenuItems(for: browser.ref, of: id) ?? []
        case .files: window?.filesLayoutItems() ?? []
        default: []
        }
    }

    /// Put an app's row away (its ✕).
    private func putAway(row: Int) {
        guard rows.indices.contains(row) else { return }
        switch rows[row] {
        case .canvas(let id, let canvas): setCanvas(canvas.ref, of: id, open: false)
        case .browser(let id, let browser): setCanvas(browser.ref, of: id, open: false)
        case .files: window?.setFilesShown(false)
        default: break
        }
    }

    /// Files under a chat: beside it, or away; another chat's comes up with it.
    private func filesClicked(_ id: UUID) {
        changedFiles[id] = nil
        seen[.files(id)] = .now
        guard id != shownSession else { window?.toggleFiles(); return }
        controller.selection = .session(id)
        window?.setFilesShown(true)
    }

    /// Chat clicked: it comes up, or from one of its apps you're back in it.
    private func chatClicked(_ id: UUID) {
        controller.selection = .session(id)
        window?.paneTree?.focusChat(id)
        refreshApps()
    }

    /// The + on a session's name: its chat comes up with what's opened from it.
    func showOpenMenu(for id: UUID, below anchor: NSView) {
        openMenu(for: id).popUp(below: anchor)
    }

    /// What else could be beside a chat.
    func openMenu(for id: UUID) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(NSMenuItem("New Browser", symbol: "globe") { [weak self] in
            guard let self, let browser = BrowserHub.hub(for: self.controller.workspace.rootURL).newBrowser(for: id) else { return }
            self.openCanvas(CanvasRef(browser: browser), of: id, alone: false)
        })
        menu.addItem(NSMenuItem("New Canvas", symbol: "paintpalette") { [weak self] in self?.window?.paneTree?.newCanvas(for: id) })
        let files = id == shownSession && window?.isFilesShown == true
        menu.addItem(NSMenuItem(files ? "Hide Files" : "Files", symbol: "doc.text") { [weak self] in self?.filesClicked(id) })
        menu.addItem(.separator())
        menu.addItem(NSMenuItem("Terminal on This Mac", symbol: "apple.terminal") { [weak self] in self?.openHostTerminal() })
        for item in menu.items { item.showingImage() }
        return menu
    }

    /// An app's row: beside its chat or not, full screen, and what only it has.
    private func appMenu(_ ref: CanvasRef, of id: UUID) -> NSMenu {
        let menu = NSMenu(), open = isOpen(ref, in: id)
        guard let app = DeskApp.make(ref, of: id, in: controller) else { return menu }
        menu.addItem(NSMenuItem("Show Only This \(app.kind)") { [weak self] in self?.openCanvas(ref, of: id, alone: true) })
        menu.addItem(NSMenuItem(open ? "Hide" : "Show Beside the Others") { [weak self] in self?.setCanvas(ref, of: id, open: !open) })
        menu.addItem(NSMenuItem("Open in Full Screen Window") { app.openInWindow() })
        let own = app.menuItems
        if !own.isEmpty { menu.addItem(.separator()) }
        own.forEach(menu.addItem)
        return menu
    }

    private func openWorkflow(_ run: WorkflowRun, in session: UUID) {
        controller.selection = .session(session)
        let taskID = controller.backgroundTasks[session]?.first { $0.runID == run.id }?.id
        let stop: (() async -> Bool)? = taskID.map { tid in { [weak self] in await self?.onStopTask?(session, tid) ?? false } }
        WorkflowWindowController.show(run, sessionID: session, workspace: controller, stop: stop)
    }
    /// Stops a session's background task (the pane that runs its chat does it).
    var onStopTask: ((UUID, String) async -> Bool)?
    func row(of id: UUID) -> Int? { rows.firstIndex(of: .session(id)) }

    /// Whether a session's subagent and workflow rows are in the list now.
    private func childRowsShown(of id: UUID) -> Bool {
        rows.contains { row in
            switch row {
            case .subagent(let info): info.sessionID == id
            case .workflow(let session, _): session == id
            default: false
            }
        }
    }

    /// Its subagent and workflow rows show: the person opened them (they're
    /// summed up in one row otherwise).
    func showsSubagents(of id: UUID) -> Bool {
        openedParents.contains(id) && childCount(of: id) > 0
    }

    /// What a session's subagents row says (empty: no row).
    func summary(of id: UUID) -> SubagentSummary {
        SubagentSummary(subagents: controller.subagents[id] ?? [], workflows: controller.workflows[id] ?? [],
                        tasks: controller.backgroundTasks[id] ?? [])
    }

    /// A session's child rows: its subagents and workflows, oldest first —
    /// the finished ones left out unless the person asked to see them.
    private func childRows(of id: UUID) -> [Row] {
        let rows = allChildRows(of: id)
        return revealedFinished.contains(id) ? rows : rows.filter { !isFinished($0) }
    }

    private func allChildRows(of id: UUID) -> [Row] {
        let subs = (controller.subagents[id] ?? []).map { (date: $0.startedAt, row: Row.subagent($0)) }
        let runs = (controller.workflows[id] ?? []).map { (date: $0.startedAt ?? .distantPast, row: Row.workflow(id, $0)) }
        return (subs + runs).sorted { $0.date < $1.date }.map(\.row)
    }

    /// Really done, so its row goes: a subagent whose transcript says its turn
    /// ended, a workflow run that's done with nothing of it still running.
    /// Failed ones stay, and so do ones only gone quiet (`.stopped` is a guess).
    private func isFinished(_ row: Row) -> Bool {
        switch row {
        case .subagent(let info): SubagentSummary.hides(info)
        case .workflow(let session, let run): SubagentSummary.hides(run, tasks: controller.backgroundTasks[session] ?? [])
        default: false
        }
    }

    /// How many of a session's subagents and workflows are hidden as finished.
    func hiddenFinishedCount(of id: UUID) -> Int {
        revealedFinished.contains(id) ? 0 : allChildRows(of: id).count(where: isFinished)
    }

    /// Show or hide a session's finished subagents and workflows.
    func setShowsFinished(_ show: Bool, of id: UUID) {
        if show { revealedFinished.insert(id); openedParents.insert(id) } else { revealedFinished.remove(id) }
        reload()
    }
    private func childCount(of id: UUID) -> Int { (controller.subagents[id]?.count ?? 0) + (controller.workflows[id]?.count ?? 0) }

    /// Opening rows that are all finished shows them (else the click would
    /// show nothing); closing them hides the finished ones again.
    func setShowsSubagents(_ show: Bool, of id: UUID) {
        if show {
            openedParents.insert(id)
            if childRows(of: id).isEmpty { revealedFinished.insert(id) }
        } else {
            openedParents.remove(id)
            revealedFinished.remove(id)
        }
        reload()
    }

    /// The subagents row was clicked: show or hide its rows — or, with only
    /// background tasks to count, open Background Tasks.
    private func summaryClicked(_ id: UUID) {
        if childCount(of: id) > 0 {
            setShowsSubagents(!childRowsShown(of: id), of: id)
        } else {
            controller.selection = .session(id)
            (view.window?.windowController as? MainWindowController)?.showBackgroundTasks()
        }
    }
    /// Live filter over `displayedSessionIDs` (session name / agent / folder).
    private var searchQuery: String = ""

    /// The shortcut that focuses the search field (Edit ▸ Find ▸ Filter
    /// Sessions), shown at its end. ⌘F stays Find in a pane.
    static let filterShortcut = "⌥⌘F"
    private let searchField = SidebarSearchField(shortcutHint: SidebarListController.filterShortcut)
    private let newSessionButton = SidebarIconButton(
        symbolName: "plus", configuration: .role(.meta, weight: .semibold), accessibilityDescription: "New Session")
    /// Hide the sidebar: in the traffic lights' band (there's no toolbar).
    private let sidebarToggle = SidebarIconButton(
        symbolName: "sidebar.left", configuration: .role(.body), accessibilityDescription: "Hide Sidebar")
    /// The window hides the sidebar (its toggle in the band).
    var onToggleSidebar: (() -> Void)?
    /// Beside it, show or hide the folder's inspector (Folder Settings), at the
    /// window's other side: brighter while it's shown. Files is a row under its chat.
    private let inspectorToggle = SidebarIconButton(
        symbolName: "sidebar.right", configuration: .role(.body), accessibilityDescription: "Show Folder Settings")
    var onToggleInspector: (() -> Void)?
    /// The two toggles are in the tabs' row above the sidebar, which starts with
    /// its folder then.
    var isUnderTabRow = false { didSet { if isUnderTabRow != oldValue { placeHeader() } } }
    private var headerTop: NSLayoutConstraint?
    private func placeHeader() {
        guard isViewLoaded else { return }
        sidebarToggle.isHidden = isUnderTabRow
        inspectorToggle.isHidden = isUnderTabRow
        headerTop?.constant = isUnderTabRow ? 12 : 42
        rail.topInset = isUnderTabRow ? 10 : 46
        railHost.rootView = rail
    }
    var inspectorShown = false { didSet { if inspectorShown != oldValue { styleInspectorToggle() } } }

    /// Overlay shown in place of the (empty) list: the container's build
    /// status while one is coming up, else "No sessions yet"/"No matches".
    /// Without this the list was just blank during a first-time build, which
    /// read as broken rather than in progress.
    private let emptyStateStack = NSStackView()
    private let emptyStateSpinner = NSProgressIndicator.spinner()
    private let emptyStateLabel = NSTextField(wrappingLabelWithString: "")

    /// The accounts, down the leading edge.
    private lazy var rail = AccountRail(colors: controller.desk, onPick: { [weak self] in self?.pickAccount($0) },
                                        onAdd: { [weak self] in self?.window?.addSection() },
                                        menu: { [weak self] in self?.window?.sectionMenu($0) })
    private lazy var railHost = NSHostingView(rootView: rail)
    /// The rail's width: none while the folder has one account.
    private var railWidth: NSLayoutConstraint?
    /// The footer: a terminal on this Mac, the Status Debug window, and Add
    /// Account while there's no rail to hold it.
    private let footer = NSStackView()
    private let footerBorder = NSView()
    private lazy var terminalButton = NSButton.symbol(
        "apple.terminal", label: "Open a Terminal on This Mac", pointSize: TypeRole.body.symbolPointSize,
        size: NSSize(width: 32, height: 30), target: self, action: #selector(openHostTerminal), id: "sidebar-terminal")
    private lazy var debugButton = NSButton.symbol(
        "ladybug", label: "Status Debug", pointSize: TypeRole.body.symbolPointSize,
        size: NSSize(width: 32, height: 30), target: self, action: #selector(statusDebugClicked), id: "sidebar-debug")
    private lazy var addAccountButton = NSButton.symbol(
        "person.badge.plus", label: "Add Account…", pointSize: TypeRole.body.symbolPointSize,
        size: NSSize(width: 32, height: 30), target: self, action: #selector(addAccountClicked), id: "sidebar-add-account")
    /// Network requests waiting in any sandbox on this Mac (hidden while none):
    /// opens the Network Requests window.
    private lazy var networkButton: NSButton = {
        let button = NSButton()
        button.configureSymbol("exclamationmark.shield.fill", label: "Network Requests", pointSize: TypeRole.body.symbolPointSize,
                               tint: .systemOrange, target: self, action: #selector(networkRequestsClicked), id: "sidebar-network-requests")
        button.imagePosition = .imageLeading
        button.font = .role(.meta)
        button.isHidden = true
        return button
    }()
    /// The window's folder, and under it the account whose chats are listed.
    private let folderHeader = SidebarFolderHeader()
    private let accountHeader = SidebarAccountHeader()
    /// A host (Mac) shell terminal window, kept open across re-clicks.
    private var hostTerminal: HostTerminalWindowController?
    /// Terminal opened to the most-recent changed-drops staging directory.
    private var dropsTerminal: HostTerminalWindowController?

    /// Open another workspace folder in its own window (Obsidian-vault style).
    /// Set by `MainWindowController`; routed to `AppDelegate.openWorkspace`.
    var onOpenWorkspace: ((URL) -> Void)?
    /// Files dropped on a session row (the window routes them to that session).
    var onDropFiles: ((UUID, [URL]) -> Void)?

    /// True while a container is building/rebuilding (drives the empty-state
    /// placeholder — session creation itself is never gated on this).
    var isBuilding: Bool { controller.isBuilding }
    init(controller: WorkspaceController) {
        self.controller = controller
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    // MARK: View

    override func loadView() {
        let container = NSView()
        container.wantsLayer = true   // its color is the desk's (see applyTheme)

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false

        let column = NSTableColumn(identifier: .init("main"))
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.headerView = nil
        // Full width: the rows draw their own 6 pt inset and fills (SidebarRows.swift).
        outline.style = .fullWidth
        outline.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        outline.selectionHighlightStyle = .none
        outline.backgroundColor = .clear   // let the explicit container color show
        outline.rowSizeStyle = .default
        outline.intercellSpacing = NSSize(width: 0, height: 1)
        outline.dataSource = self
        outline.delegate = self
        outline.allowsMultipleSelection = true
        outline.setAccessibilityLabel("Sessions")
        outline.registerForDraggedTypes([.fileURL, .sandshellSession])
        outline.setDraggingSourceOperationMask(.copy, forLocal: false)
        // Sessions drag onto the detail area's panes (split or replace there),
        // and up and down the list.
        outline.setDraggingSourceOperationMask([.move, .copy], forLocal: true)
        outline.target = self
        outline.action = #selector(rowClicked)
        outline.doubleAction = #selector(rowDoubleClicked)
        outline.menuProvider = { [weak self] row in self?.contextMenu(forRow: row) }
        outline.onKeyChange = { [weak self] in self?.refreshApps() }
        outline.onDeleteKey = { [weak self] in self?.closeSelectedSession() }
        outline.onReturnKey = { [weak self] in
            guard let self else { return }
            if let info = self.subagent(atRow: self.outline.selectedRow) {
                return SubagentWindowController.show(info, workspace: self.controller)
            }
            if let wf = self.workflow(atRow: self.outline.selectedRow) { return self.openWorkflow(wf.run, in: wf.session) }
            self.beginRenameSelected()
        }
        outline.onArrow = { [weak self] right in
            guard let self else { return false }
            let row = self.outline.selectedRow
            if let id = self.sessionID(atRow: row) {
                // →: unfold it, then its subagents; ← the other way.
                let folded = self.isFolded(id)
                if !folded, self.childCount(of: id) > 0, self.childRowsShown(of: id) != right {
                    self.setShowsSubagents(right, of: id)
                    return true
                }
                guard folded == right else { return false }
                self.setFolded(!right, of: id)
                return true
            }
            // ← on a subagent: up to its session.
            if !right, let session = self.parentSession(ofRow: row), let parent = self.row(of: session) {
                self.outline.selectRowIndexes([parent], byExtendingSelection: false)
                return true
            }
            return false
        }
        // Reduce Motion / Increase Contrast changed: redraw the rows. (NSWorkspace
        // posts it on its own center, not the default one.)
        NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.reload() }
            .store(in: &cancellables)
        scroll.documentView = outline

        // ── The accounts; the folder with the sidebar's one +, over the picked account.
        railHost.sizingOptions = []
        railHost.safeAreaRegions = []
        railHost.translatesAutoresizingMaskIntoConstraints = false
        accountHeader.translatesAutoresizingMaskIntoConstraints = false
        folderHeader.translatesAutoresizingMaskIntoConstraints = false
        folderHeader.headerMenu = { [weak self] in self?.workspaceMenu() }
        folderHeader.onDuplicate = { (NSApp.delegate as? AppDelegate)?.duplicateWindow(nil) }
        accountHeader.headerMenu = { [weak self] in self.flatMap { $0.window?.sectionMenu($0.shownPlace) } }

        newSessionButton.translatesAutoresizingMaskIntoConstraints = false
        newSessionButton.target = self
        newSessionButton.action = #selector(newSessionButtonClicked)
        newSessionButton.toolTip = "New Session"
        sidebarToggle.translatesAutoresizingMaskIntoConstraints = false
        sidebarToggle.target = self
        sidebarToggle.action = #selector(sidebarToggleClicked)
        sidebarToggle.toolTip = "Hide Sidebar (⌃⌘S)"
        sidebarToggle.setAccessibilityIdentifier("sidebar-hide")
        inspectorToggle.translatesAutoresizingMaskIntoConstraints = false
        inspectorToggle.target = self
        inspectorToggle.action = #selector(inspectorToggleClicked)
        inspectorToggle.setAccessibilityIdentifier("sidebar-folder-settings")

        // ── The search field — the sidebar's one search.
        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.onChange = { [weak self] text in
            self?.searchQuery = text
            self?.reload()
        }
        searchField.onMoveDown = { [weak self] in
            guard let self, !self.displayedSessionIDs.isEmpty else { return }
            self.view.window?.makeFirstResponder(self.outline)
            if self.outline.selectedRow < 0 { self.controller.selection = .session(self.displayedSessionIDs[0]) }
        }
        searchField.toolTip = "Search sessions (\(Self.filterShortcut))"

        emptyStateLabel.alignment = .center
        emptyStateLabel.font = .role(.body)
        emptyStateLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyStateStack.orientation = .vertical
        emptyStateStack.alignment = .centerX
        emptyStateStack.spacing = 8
        emptyStateStack.translatesAutoresizingMaskIntoConstraints = false
        emptyStateStack.isHidden = true
        emptyStateStack.setAccessibilityIdentifier("sidebar-empty-state")
        emptyStateLabel.setAccessibilityIdentifier("sidebar-empty-state-label")
        emptyStateStack.addArrangedSubview(emptyStateSpinner)
        emptyStateStack.addArrangedSubview(emptyStateLabel)

        footer.translatesAutoresizingMaskIntoConstraints = false
        footer.orientation = .horizontal
        footer.spacing = 4
        footer.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        footer.setViews([terminalButton, debugButton, addAccountButton, networkButton], in: .leading)
        footer.setAccessibilityIdentifier("sidebar-footer")
        footerBorder.translatesAutoresizingMaskIntoConstraints = false
        footerBorder.wantsLayer = true

        for v in [railHost, folderHeader, accountHeader, newSessionButton, sidebarToggle, inspectorToggle, searchField, scroll, emptyStateStack,
                  footerBorder, footer] as [NSView] {
            container.addSubview(v)
        }
        let railWidth = railHost.widthAnchor.constraint(equalToConstant: AccountRail.width)
        self.railWidth = railWidth
        let headerTop = folderHeader.topAnchor.constraint(equalTo: container.topAnchor, constant: 42)
        self.headerTop = headerTop
        NSLayoutConstraint.activate([
            railHost.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            railHost.topAnchor.constraint(equalTo: container.topAnchor),
            railHost.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            railWidth,

            // The traffic lights' band, with the window's two toggles at its
            // end, as its sides are: the sidebar's, then Files'.
            sidebarToggle.centerYAnchor.constraint(equalTo: container.topAnchor, constant: TrafficLightInsetWindow.lightsCenter),
            sidebarToggle.trailingAnchor.constraint(equalTo: inspectorToggle.leadingAnchor, constant: -4),
            sidebarToggle.widthAnchor.constraint(equalToConstant: 26),
            sidebarToggle.heightAnchor.constraint(equalToConstant: 26),
            inspectorToggle.centerYAnchor.constraint(equalTo: sidebarToggle.centerYAnchor),
            inspectorToggle.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            inspectorToggle.widthAnchor.constraint(equalToConstant: 26),
            inspectorToggle.heightAnchor.constraint(equalToConstant: 26),
            headerTop,
            folderHeader.leadingAnchor.constraint(equalTo: railHost.trailingAnchor, constant: SidebarMetrics.rowInset),
            folderHeader.trailingAnchor.constraint(lessThanOrEqualTo: newSessionButton.leadingAnchor, constant: -6),
            accountHeader.topAnchor.constraint(equalTo: folderHeader.bottomAnchor, constant: 2),
            accountHeader.leadingAnchor.constraint(equalTo: folderHeader.leadingAnchor),
            accountHeader.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -SidebarMetrics.rowInset),
            newSessionButton.centerYAnchor.constraint(equalTo: folderHeader.centerYAnchor),
            newSessionButton.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            newSessionButton.widthAnchor.constraint(equalToConstant: 28),
            newSessionButton.heightAnchor.constraint(equalToConstant: 28),

            searchField.topAnchor.constraint(equalTo: accountHeader.bottomAnchor, constant: 8),
            searchField.leadingAnchor.constraint(equalTo: railHost.trailingAnchor, constant: 12),
            searchField.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),

            scroll.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 4),
            scroll.leadingAnchor.constraint(equalTo: railHost.trailingAnchor),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: footerBorder.topAnchor),
            footerBorder.leadingAnchor.constraint(equalTo: railHost.trailingAnchor, constant: 12),
            footerBorder.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            footerBorder.bottomAnchor.constraint(equalTo: footer.topAnchor),
            footerBorder.heightAnchor.constraint(equalToConstant: 1),
            footer.leadingAnchor.constraint(equalTo: railHost.trailingAnchor),
            footer.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            footer.heightAnchor.constraint(equalToConstant: 40),

            emptyStateStack.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            emptyStateStack.centerYAnchor.constraint(equalTo: scroll.centerYAnchor, constant: -20),
            emptyStateStack.leadingAnchor.constraint(greaterThanOrEqualTo: scroll.leadingAnchor, constant: 20),
            emptyStateStack.trailingAnchor.constraint(lessThanOrEqualTo: scroll.trailingAnchor, constant: -20),
            emptyStateLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 170),
        ])
        self.view = container
        placeHeader()
    }

    /// The sidebar's colors: the desk's (`DeskColors`).
    private var palette: SidebarPalette { SidebarPalette(controller.desk) }

    private func applyTheme() {
        let desk = controller.desk, p = palette
        // Its controls draw for its own darkness: it can be dark in a light window.
        view.appearance = NSAppearance(named: desk.sidebarIsDark ? .darkAqua : .aqua)
        view.layer?.backgroundColor = nil   // the desk is behind it
        searchField.style(p)
        emptyStateLabel.textColor = p.muted
        newSessionButton.contentTintColor = p.foreground
        newSessionButton.restingBackgroundColor = p.selectedFill
        newSessionButton.hoverBackgroundColor = p.background.mixed(with: p.foreground, 0.2)
        newSessionButton.layer?.cornerRadius = 8
        sidebarToggle.contentTintColor = p.muted
        sidebarToggle.hoverBackgroundColor = p.hoverFill
        styleInspectorToggle()
        footerBorder.layer?.backgroundColor = p.separator.cgColor
        for button in [terminalButton, debugButton, addAccountButton] { button.contentTintColor = p.muted }
        rail.colors = desk
        refreshAccounts()
    }

    // MARK: Accounts

    /// The account whose chats are listed: the open chat's, or one picked that
    /// has none yet.
    var shownPlace: AgentPlace { controller.currentPlace }
    /// The account the list was made for.
    private var listedPlace: AgentPlace?
    /// The chat last open in each account: picking the account goes back to it.
    private var lastShown: [AgentPlace: UUID] = [:]

    /// An account's tile: its chats, with the one last open there.
    func pickAccount(_ place: AgentPlace) {
        if !searchQuery.isEmpty { searchField.clear() }
        guard place != shownPlace else { return }
        let here = controller.sessionOrder.map(\.id).filter { id in controller.session(id: id).map { controller.place(of: $0) } == place }
        if let id = lastShown[place].flatMap({ here.contains($0) ? $0 : nil }) ?? here.first {
            controller.selection = .session(id)
        } else {
            controller.pickedPlace = place
            reload()
        }
    }

    /// The accounts' tiles and the heading, as they are now.
    private func refreshAccounts() {
        let palette = self.palette
        let root = controller.workspace.rootURL
        folderHeader.show(controller.isChats ? "Chats" : root.lastPathComponent, mark: controller.rootProfile.menuImage(side: SidebarMetrics.badgeSide),
                          tip: "\(root.path(percentEncoded: false).tildeAbbreviated)\nClick to open another folder in its own window",
                          palette: palette)
        accountHeader.show(section(shownPlace), tip: sectionTip(shownPlace), palette: palette)
        var rail = self.rail
        rail.shown = shownPlace
        let sandboxBuilding = controller.containerPhases[controller.sandboxAgent]?.isBuilding == true
            || controller.sandboxBusy.contains(controller.containerName(for: controller.sandboxAgent))
        rail.tiles = controller.places.map { place in
            let states = controller.sessions(in: place).map { SessionRowStatus.state(of: controller.runtime($0.id)) }
            let section = section(place)
            return .init(place: place, title: section.account.text, placeLine: section.placeLine,
                         needsYou: states.contains(.needsYou), isWorking: states.contains(.working),
                         isBuilding: !place.isMac && sandboxBuilding)
        }
        // One account needs no rail: Add Account waits in the footer.
        let showsRail = rail.tiles.count > 1
        railHost.isHidden = !showsRail
        railWidth?.constant = showsRail ? AccountRail.width : 0
        addAccountButton.isHidden = showsRail
        guard rail.tiles != self.rail.tiles || rail.shown != self.rail.shown || rail.colors != railHost.rootView.colors else { return }
        self.rail = rail
        railHost.rootView = rail
    }

    private var window: MainWindowController? { view.window?.windowController as? MainWindowController }

    @objc private func sidebarToggleClicked() { onToggleSidebar?() }
    @objc private func inspectorToggleClicked() { onToggleInspector?() }
    private func styleInspectorToggle() {
        let p = palette, label = inspectorShown ? "Hide Folder Settings" : "Show Folder Settings"
        inspectorToggle.contentTintColor = inspectorShown ? p.foreground : p.muted
        inspectorToggle.restingBackgroundColor = inspectorShown ? p.selectedFill : .clear
        inspectorToggle.hoverBackgroundColor = inspectorShown ? p.selectedFill : p.hoverFill
        inspectorToggle.toolTip = label + " (⇧⌘,)"
        inspectorToggle.setAccessibilityLabel(label)
    }
    #if DEBUG
    /// Tests: the inspector's toggle, and the folder's menu.
    var debugInspectorToggle: SidebarIconButton { inspectorToggle }
    var debugFolderHeader: NSView { folderHeader }
    func debugWorkspaceMenu() -> NSMenu { workspaceMenu() }
    #endif
    @objc private func addAccountClicked() { window?.addSection() }
    @objc private func statusDebugClicked() { openStatusDebugWindow() }
    @objc private func networkRequestsClicked() { NetworkRequestsWindowController.shared.show() }

    /// The footer's count of network requests waiting, every sandbox's.
    func showNetworkRequests(_ requests: [NetworkRequest]) {
        networkButton.isHidden = requests.isEmpty
        guard !requests.isEmpty else { return }
        let sandboxes = Set(requests.map(\.sandbox)).count
        networkButton.title = requests.count == 1 ? "\(requests[0].host) waits" : "\(requests.count) hosts wait"
        networkButton.toolTip = "\(requests.count) network request\(requests.count == 1 ? "" : "s") waiting in "
            + "\(sandboxes) sandbox\(sandboxes == 1 ? "" : "es"): " + requests.prefix(5).map { "\($0.host) (\($0.sandbox))" }.joined(separator: ", ")
    }
    #if DEBUG
    /// Self-test: whether the rail shows, and the footer's buttons that do, left to right.
    var debugShowsRail: Bool { !railHost.isHidden }
    var debugFooterButtons: [String] {
        [terminalButton, debugButton, addAccountButton, networkButton].filter { !$0.isHidden }.compactMap { $0.accessibilityIdentifier() }
    }
    #endif

    override func viewDidLoad() {
        super.viewDidLoad()
        applyTheme()
        NetworkRequests.shared.$pending.removeDuplicates()
            .sink { [weak self] in self?.showNetworkRequests($0) }
            .store(in: &cancellables)
        // A pane's "Edit Kits…" / "Edit Mounts…" opens this workspace's settings there.
        NotificationCenter.default.publisher(for: InspectorView.openRequest)
            .sink { [weak self] note in
                guard let self, note.object as? WorkspaceController === self.controller,
                      let raw = note.userInfo?["pane"] as? String, let pane = FolderSettingsPane(rawValue: raw),
                      let main = self.view.window?.windowController as? MainWindowController else { return }
                main.setFolderSettingsShown(true, pane: pane)
            }
            .store(in: &cancellables)
        // Its colors are the folder's, in the theme's light or dark.
        controller.$rootProfile.dropFirst().map { _ in () }.merge(with: controller.theme.$colors.dropFirst().map { _ in () })
            .sink { [weak self] in
                self?.applyTheme()
                self?.reload()
            }.store(in: &cancellables)
        reload()
        // Reload only on structural changes (revision), not on selection/busy —
        // otherwise selecting a row or opening an inline editor would tear the
        // outline down. `dropFirst` skips the value emitted on subscribe.
        controller.$revision.dropFirst().sink { [weak self] _ in
            self?.reload()
        }.store(in: &cancellables)
        // Reflect programmatic selection changes (e.g. ⌘⇧[/] cycling) in the
        // outline highlight without reloading.
        controller.$selection.sink { [weak self] sel in
            guard let self else { return }
            let previous = self.lastActiveSession
            self.lastActiveSession = if case let .session(id) = sel { id } else { nil }
            self.controller.pickedPlace = nil
            if let id = self.lastActiveSession, let session = self.controller.session(id: id) {
                self.lastShown[self.controller.place(of: session)] = id
            }
            // Another account's chat: its account's chats are listed.
            if self.listedPlace != nil, self.listedPlace != self.shownPlace { self.reload() }
            self.syncSelection(sel)
            // The newly-shown title at full strength at once (and the previous
            // one dimmed unless it's live) — no wait for the terminal to launch.
            self.refreshActive(previous)
            self.refreshActive(self.lastActiveSession)
            // Which rows are open in another pane follows the focused pane.
            self.refreshRowFills()
            self.listApps(of: self.lastActiveSession)
        }.store(in: &cancellables)
        // A canvas made, renamed, its options or choice changed (a write that
        // changes none of that leaves the rows be).
        Publishers.Merge(controller.$canvases.dropFirst().map { _ in () }, controller.$browsers.dropFirst().map { _ in () }).sink { [weak self] in
            guard let self, !self.reloading else { return }
            func shown(_ rows: [Row]) -> [String] {
                rows.compactMap {
                    switch $0 {
                    case .canvas(_, let c): "\(c.ref) \(c.title) \(c.detail)"
                    case .moreCanvases(_, let hidden): "\(hidden)"
                    case .browser(_, let b): "\(b.id) \(b.title) \(b.address)"
                    default: nil
                    }
                }
            }
            if shown(self.rows) != shown(self.displayedSessionIDs.flatMap(self.appRows)) { self.reloadAfterEvent() }
            else { self.refreshApps() }
        }.store(in: &cancellables)
        // What an agent is drawing now.
        controller.$drawingCanvases.dropFirst().removeDuplicates()
            .sink { [weak self] _ in self?.refreshApps() }
            .store(in: &cancellables)
        // The subagents row counts running background tasks: reload when that
        // count changes (not on every write their output gets).
        controller.$backgroundTasks.dropFirst()
            .map { $0.mapValues { $0.count { $0.isRunning && ($0.kind == .shell || $0.kind == .monitor) } } }
            .removeDuplicates()
            .sink { [weak self] _ in self?.reloadAfterEvent() }
            .store(in: &cancellables)
        // Folder Settings ▸ General ▸ Sidebar Rows.
        NotificationCenter.default.publisher(for: SidebarDensity.didChange).map { _ in }
            .merge(with: controller.theme.$prefs.map(\.sidebarRows).removeDuplicates().dropFirst().map { _ in })
            .sink { [weak self] in self?.reload() }
            .store(in: &cancellables)
        // Only when a row would change: a running subagent's or workflow's
        // transcripts are written all the time, and every poll would rebuild
        // the list. (One reload for a poll that changes both.)
        controller.$subagents.dropFirst().map { $0.mapValues { $0.map(\.asShown) } }.removeDuplicates().sink { [weak self] _ in
            self?.reloadAfterEvent()
        }.store(in: &cancellables)
        controller.$workflows.dropFirst().map { $0.mapValues { $0.map(\.asShown) } }.removeDuplicates().sink { [weak self] _ in
            self?.reloadAfterEvent()
        }.store(in: &cancellables)
        controller.$runtimes.dropFirst().sink { [weak self] runtimes in
            self?.runtimesChanged(runtimes)
        }.store(in: &cancellables)
        // A design session's agent started or stopped drawing: its mark pulses, in place.
        controller.$drawingSessions.dropFirst().removeDuplicates().sink { [weak self] drawing in
            guard let self, !self.reloading else { return }
            for row in 0..<self.outline.numberOfRows {
                guard let cell = self.outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? SessionCellView,
                      let id = cell.sessionID else { continue }
                cell.setDrawing(drawing.contains(id))
            }
        }.store(in: &cancellables)
        // Tick the work timer label on working rows via the workspace clock.
        controller.clockTick.dropFirst()
            .sink { [weak self] _ in self?.tickWorkingTimers() }
            .store(in: &cancellables)
        // Tick the relative "3m" labels on idle rows. Cheap and low-frequency.
        Timer.publish(every: 30, tolerance: 5, on: .main, in: .common).autoconnect()
            .sink { [weak self] _ in self?.refreshRelativeTimes() }
            .store(in: &cancellables)
        // The build-status placeholder tracks activity text directly — it must
        // update the moment a build starts/finishes, not wait for a `revision`
        // bump (creating the first session's container doesn't touch folders/
        // sessions at all, so revision never fires for it).
        controller.$activity.dropFirst().sink { [weak self] _ in
            self?.updateEmptyState()
        }.store(in: &cancellables)
    }

    /// Shown in place of the (empty) session list: the container's build
    /// status while one is coming up, else a "no sessions"/"no matches" hint.
    /// The empty-state placeholder's text while it's showing (scripting status).
    var emptyStateText: String? { emptyStateStack.isHidden ? nil : emptyStateLabel.stringValue }

    private func updateEmptyState() {
        // Only ever in place of an empty list: with rows showing, the build
        // status belongs to the pane (it says "Building …" there), and the
        // placeholder would sit on top of the rows.
        if !displayedSessionIDs.isEmpty {
            emptyStateSpinner.stopAnimation(nil)
            emptyStateStack.isHidden = true
        } else if controller.isBuilding, let activity = controller.activity {
            emptyStateSpinner.isHidden = false
            emptyStateSpinner.startAnimation(nil)
            emptyStateLabel.stringValue = activity
            emptyStateStack.isHidden = false
        } else {
            emptyStateSpinner.stopAnimation(nil)
            emptyStateSpinner.isHidden = true
            emptyStateLabel.stringValue = searchQuery.isEmpty ? "No sessions yet" : "No matches"
            emptyStateStack.isHidden = false
        }
    }

    /// Working rows' elapsed time, every second (the workspace clock).
    private func tickWorkingTimers() {
        guard !reloading else { return }
        for id in displayedSessionIDs where SessionRowStatus.state(of: controller.runtime(id)) == .working {
            guard let row = row(of: id),
                  let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? SessionCellView else { continue }
            cell.setTime(timeText(id))
        }
    }

    private func refreshRelativeTimes() {
        guard !reloading else { return }
        for id in displayedSessionIDs where controller.lastActivity(id) != nil {
            updateSessionRow(id)
        }
        refreshApps()
        // Finished subagents and workflows say when they finished.
        let finished = (Range(outline.rows(in: outline.visibleRect)) ?? 0..<0).filter {
            subagent(atRow: $0).map { !$0.isRunning } ?? (workflow(atRow: $0) != nil)
        }
        if !finished.isEmpty { outline.reloadData(forRowIndexes: IndexSet(finished), columnIndexes: [0]) }
    }

    private var lastRuntimes: [UUID: SessionRuntime] = [:]

    private func runtimesChanged(_ new: [UUID: SessionRuntime]) {
        var needsReorder = false
        for id in Set(new.keys).union(lastRuntimes.keys) where new[id] != lastRuntimes[id] {
            if lastRuntimes[id]?.status == .working, new[id]?.status != .working { turnEnded(id) }
            updateSessionRow(id)
            // Rank changes (it needs you, starts or stops working) and finished
            // turns are structural: resort. Every other field (the timer,
            // activity while it works) updates the row in place, above, so
            // nothing jumps around while a timer ticks.
            if SessionRowStatus.rank(new[id]) != SessionRowStatus.rank(lastRuntimes[id])
                || new[id]?.status != lastRuntimes[id]?.status { needsReorder = true }
        }
        lastRuntimes = new
        // (An account's tile shows no more of a chat than its rank does.)
        if needsReorder { reload() } else { refreshApps() }
    }

    private var lastActiveSession: UUID?

    /// The row stands out (its title at full strength) while it's shown in the
    /// focused pane — or picked in the list.
    private func isSelected(_ id: UUID) -> Bool {
        controller.selection == .session(id)
    }

    /// Update a session row's emphasis in place (no rebuild).
    private func refreshActive(_ id: UUID?) {
        guard let id, let row = row(of: id),
              let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? SessionCellView
        else { return }
        cell.setSelected(isSelected(id))
    }

    /// A session row's status line, as its runtime says now (a working card
    /// whose plan has its own line says its model instead of the count).
    private func status(_ id: UUID) -> SessionRowStatus {
        let runtime = controller.runtime(id)
        let planOnOwnLine = !(card(id)?.steps.isEmpty ?? true)
        return SessionRowStatus.of(runtime, agent: controller.session(id: id)?.agent ?? .claude, planOnOwnLine: planOnOwnLine)
    }

    /// A card's detail (what it asks, its plan's steps, your recent prompts), as it is now.
    private func card(_ id: UUID) -> SessionRowStatus.Card? {
        SessionRowStatus.card(controller.runtime(id), prompts: recentPrompts(id), density: density)
    }

    /// What you sent a session lately, newest first: its own list (a session
    /// saved before it kept one: its first prompt), less a prompt that's its name.
    private func recentPrompts(_ id: UUID) -> [String] {
        guard let s = controller.session(id: id) else { return [] }
        let name = controller.displayName(of: s).oneLine
        let prompts = s.recentPrompts.isEmpty ? s.firstPrompt.map { [$0.oneLine] } ?? [] : s.recentPrompts
        return prompts.filter { $0 != name }
    }

    /// Each card's detail's shape as last laid out: a change re-measures the row.
    private var rowCardShapes: [UUID: [Int]] = [:]

    private func timeText(_ id: UUID) -> String? {
        SessionRowStatus.time(controller.runtime(id), lastActivity: controller.lastActivity(id))
    }

    /// Update a session row's state-driven bits *in place* (no cell rebuild),
    /// so its spinner turns on instead of restarting each poll.
    private func updateSessionRow(_ id: UUID) {
        guard !reloading, let row = row(of: id),
              let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? SessionCellView
        else { return }   // off-screen rows reconfigure fresh when they reappear
        let card = card(id)
        cell.update(status: status(id), time: timeText(id), selected: isSelected(id),
                    live: controller.runtime(id)?.isLive == true, card: card, fold: fold(id))
        // Lines came or went (a step, a quote, the ask): the row takes its new height.
        let shape = card?.shape ?? []
        if rowCardShapes[id] != shape {
            rowCardShapes[id] = shape
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.15
                outline.noteHeightOfRows(withIndexesChanged: IndexSet(integer: row))
            }
        }
    }

    /// The rows' fills: where you are, or the rows picked when there are
    /// several; and the line's gaps for its marks.
    private func refreshRowFills() {
        let here = hereRow
        outline.enumerateAvailableRowViews { rowView, row in
            guard let rowView = rowView as? SidebarRowView, rows.indices.contains(row) else { return }
            dress(rowView, row: row, here: here)
            rowView.needsDisplay = true
        }
    }

    private func dress(_ view: SidebarRowView, row: Int, here: Row.ID?) {
        view.isHere = rows[row].id == here
        // The shown session's name isn't filled while its chat or an app under it is.
        view.fillsWhenSelected = here == nil || sessionID(atRow: row) == nil
        view.railHasMark = app(atRow: row)?.mark != nil
    }

    /// The folder-name segment for a session's subtitle (nil for the root
    /// folder, which needs no extra label since it's the common case).
    private func workdirName(for session: Session) -> String? {
        guard let folder = controller.folder(id: session.folderID), !folder.isRoot else { return nil }
        return (folder.relativePath as NSString).lastPathComponent
    }

    /// Whether `session` matches the live search filter (name / agent / folder).
    private func matchesSearch(_ session: Session) -> Bool {
        Self.matches(searchQuery, in: [controller.displayName(of: session), session.agent.displayName, workdirName(for: session)])
    }

    /// Whether any of `fields` contains `query`, as Finder matches (ignoring
    /// case and accents: "cafe" finds "Café"). An empty query matches all.
    nonisolated static func matches(_ query: String, in fields: [String?]) -> Bool {
        query.isEmpty || fields.contains { $0?.localizedStandardContains(query) == true }
    }

    // MARK: Reload (preserving selection)

    /// A reload asked for while a row was being renamed (run when it ends).
    private var pendingReload = false
    /// A rename just ended: reloads wait for the rest of the event that ended it.
    private var endingRename = false
    /// A reload is on its way (`reloadAfterEvent`), and whether it then brings
    /// the shown session's row into view.
    private var reloadScheduled = false
    private var revealShownAfterReload = false

    /// Run `body` once the event being handled is over — a click's mouse-up
    /// included. (The main queue is also served in the table's tracking loop
    /// between mouse-down and -up, where the table still goes by the row index
    /// it pressed: a reload there moves another row under the click.)
    private static func afterEvent(_ body: @escaping @MainActor @Sendable () -> Void) {
        RunLoop.main.perform(inModes: [.default, .modalPanel]) { MainActor.assumeIsolated(body) }
    }

    /// Reload once the event being handled is over, however often it's asked
    /// for meanwhile.
    private func reloadAfterEvent(revealingShown: Bool = false) {
        if revealingShown { revealShownAfterReload = true }
        guard !reloadScheduled else { return }
        reloadScheduled = true
        Self.afterEvent { [weak self] in
            guard let self else { return }
            let reveal = self.revealShownAfterReload
            self.revealShownAfterReload = false
            if self.reloadScheduled { self.reload() }
            if reveal, !self.pendingReload { self.revealShown() }
        }
    }

    /// Keep the shown session's row (or the picked row under it) in view: rows
    /// above it come and go with the selection.
    private func revealShown() {
        guard let id = shownSession else { return }
        let last = outline.selectedRow
        let target = rows.indices.contains(last) && rows[last].sessionID == id ? last : row(of: id)
        if let target { outline.scrollRowToVisible(target) }
    }

    private func reload() {
        guard !reloading else { return }
        reloadScheduled = false
        // Rebuilding the rows would throw the rename's editor away mid-typing
        // (and, as it ends, move rows under the click that ended it).
        if renamingID != nil || endingRename { pendingReload = true; return }
        pendingReload = false
        reloading = true
        defer { reloading = false }

        // What's picked, by identity: rows come, go and move with every reload.
        let picked = Set(outline.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].id : nil })
        let order = controller.sessionOrder
        let matching = order.compactMap { controller.session(id: $0.id) }.filter(matchesSearch)
        let inPlace = Dictionary(uniqueKeysWithValues: matching.map { ($0.id, controller.place(of: $0)) })
        let accounts = controller.places.map { place in
            (place: place, sessions: matching.map(\.id).filter { inPlace[$0] == place })
        }
        let searching = !searchQuery.isEmpty, shown = shownPlace
        listedPlace = shown
        displayedSessionIDs = accounts.filter { searching || $0.place == shown }.flatMap(\.sessions)
        // Under its source only where that's in the same account's list.
        nestedForkIDs = Set(order.filter { entry in
            entry.nestedUnder.flatMap { inPlace[$0] }.map { $0 == inPlace[entry.id] } == true
        }.map(\.id))
        rows = Self.listedRows(accounts, shown: shown, searching: searching) { id in
            guard !isFolded(id) else { return [.session(id)] }
            return [.session(id)] + appRows(of: id) + (summary(of: id).isEmpty ? [] : [.summary(id)])
                + (showsSubagents(of: id) ? childRows(of: id) : [])
        }
        outline.reloadData()
        applySelectionToOutline(keeping: picked)
        markSeen()
        updateEmptyState()
        refreshRowFills()
        refreshAccounts()
    }

    /// The accounts as they are now (their sandbox's state, whose they are),
    /// and the apps' rows, in place.
    func refreshSections() {
        guard !reloading, isViewLoaded else { return }
        // Its last session went, or the account did.
        if searchQuery.isEmpty, listedPlace != shownPlace { return reloadAfterEvent() }
        refreshAccounts()
        refreshApps()
    }

    /// What an account's popovers hang from, while it's the one shown.
    func sectionButton(_ place: AgentPlace) -> NSView? { isViewLoaded && shownPlace == place ? accountHeader : nil }

    private func section(_ place: AgentPlace) -> SidebarSection {
        SidebarSection(place: place, account: controller.accountTitle(place),
                       state: place.isMac ? nil : SidebarSection.state(controller.containerPhases[controller.sandboxAgent]))
    }

    private func sectionTip(_ place: AgentPlace) -> String? {
        place.isMac ? "Runs on this Mac, as you, with no sandbox: it can open and change anything you can." : window?.sandboxTip
    }

    /// The session the detail shows (the controller's selection).
    private var shownSession: UUID? {
        if case let .session(id) = controller.selection { return id }
        return nil
    }

    private func applySelectionToOutline(keeping picked: Set<Row.ID> = []) {
        let select = Self.rowsToSelect(keeping: picked, shown: shownSession, in: rows)
        if select.isEmpty { outline.deselectAll(nil) } else { outline.selectRowIndexes(select, byExtendingSelection: false) }
    }

    /// The rows to pick after a reload: those picked before, wherever they are
    /// now — when the shown session (or a row under it) is still among them —
    /// else the shown session's row.
    nonisolated static func rowsToSelect(keeping picked: Set<Row.ID>, shown: UUID?, in rows: [Row]) -> IndexSet {
        guard let shown else { return [] }
        let kept = IndexSet(rows.indices.filter { picked.contains(rows[$0].id) })
        if kept.contains(where: { rows[$0].sessionID == shown }) { return kept }
        return rows.firstIndex(of: .session(shown)).map { IndexSet(integer: $0) } ?? []
    }

    /// Move the outline highlight to match `sel` (programmatic selection), with
    /// a guard so the resulting `selectionDidChange` doesn't write back.
    private func syncSelection(_ sel: SidebarSelection?) {
        guard !reloading else { return }
        var targetRow = -1
        if case let .session(id) = sel, let row = row(of: id) {
            targetRow = row
            updateSessionRow(id)   // selecting a session marks it seen — clear the dot
            // One of its subagents is the picked row: leave it.
            if parentSession(ofRow: outline.selectedRow) == id { return }
        }
        guard targetRow != outline.selectedRow else { return }
        // Part of a multi-selection the person made: keep it.
        if targetRow >= 0, outline.selectedRowIndexes.count > 1, outline.selectedRowIndexes.contains(targetRow) { return }
        let previousRow = outline.selectedRow
        settingSelection = true
        defer { settingSelection = false }
        if targetRow >= 0 {
            outline.selectRowIndexes([targetRow], byExtendingSelection: false)
            outline.scrollRowToVisible(targetRow)
        } else {
            outline.deselectAll(nil)
        }
        // selectionHighlightStyle = .none means AppKit won't automatically
        // redraw row views on programmatic selection changes — force it.
        if previousRow >= 0 { outline.rowView(atRow: previousRow, makeIfNecessary: false)?.needsDisplay = true }
        if targetRow >= 0 { outline.rowView(atRow: targetRow, makeIfNecessary: false)?.needsDisplay = true }
    }

    // MARK: Actions

    /// Single click: (re)publish the selection — even if unchanged — so the
    /// detail pane re-launches a session whose terminal hasn't started yet
    /// (re-clicking an already-selected row doesn't fire selectionDidChange).
    /// A ⌘- or ⇧-click only changes what's picked (selectionDidChange did that):
    /// republishing its row would undo a ⌘-click that unpicked it.
    /// Double-click: rename a session in place (a subagent opens its window).
    @objc private func rowDoubleClicked() { doubleClicked(row: outline.clickedRow) }

    private func doubleClicked(row: Int) {
        guard row >= 0 else { return }
        if let info = subagent(atRow: row) { return SubagentWindowController.show(info, workspace: controller) }
        guard let id = sessionID(atRow: row) else { return }
        Self.afterEvent { [weak self] in self?.beginRename(id) }
    }

    @objc private func rowClicked() {
        let row = outline.clickedRow
        let modifiers = NSApp.currentEvent?.modifierFlags ?? []
        // The subagents row isn't picked: a click shows or hides its rows.
        if let id = summarySession(atRow: row) {
            guard modifiers.isDisjoint(with: [.command, .shift]) else { return }
            return Self.afterEvent { [weak self] in self?.summaryClicked(id) }
        }
        // Nor are a chat's apps: a click opens one.
        let alone = modifiers.contains(.option)
        if rows.indices.contains(row) {
            switch rows[row] {
            case .canvas(let id, let canvas):
                return Self.afterEvent { [weak self] in self?.appClicked(canvas.ref, of: id, alone: alone) }
            case .browser(let id, let browser):
                return Self.afterEvent { [weak self] in self?.appClicked(browser.ref, of: id, alone: alone) }
            case .files(let id): return Self.afterEvent { [weak self] in self?.filesClicked(id) }
            case .chat(let id): return Self.afterEvent { [weak self] in self?.chatClicked(id) }
            case .moreCanvases(let id, let hidden):
                if hidden > 0 { showsAllCanvases.insert(id) } else { showsAllCanvases.remove(id) }
                return reloadAfterEvent()
            case .account: return
            default: break
            }
        }
        guard modifiers.isDisjoint(with: [.command, .shift]), outline.selectedRowIndexes.contains(row) else { return }
        if let info = subagent(atRow: row) {
            controller.selection = .session(info.sessionID)
            return SubagentWindowController.show(info, workspace: controller)
        }
        if let wf = workflow(atRow: row) { return openWorkflow(wf.run, in: wf.session) }
        guard let id = sessionID(atRow: row) else { return }
        controller.selection = .session(id)
    }

    /// Create a blank folder (its look/rename lives in the Folders inspector
    /// pane now — there's no sidebar row to rename inline).
    @objc private func newFolderClicked() {
        controller.addFolder(name: "New Folder")
    }

    /// "Add Folder…" / "Choose Existing Folder…" — register an existing
    /// (possibly nested) subfolder via a picker.
    @objc private func addExistingFolderClicked() {
        controller.chooseExistingFolder()
    }

    private struct NewSessionRequest {
        let folderID: UUID
        let agent: AgentKind
        /// When set (and different from `agent`), attach to that agent's sandbox
        /// — e.g. a shell opened inside the claude/codex container.
        var containerAgent: AgentKind? = nil
        /// Native chat (ACP) instead of a terminal.
        var chat = false
        /// The section it starts in.
        let place: AgentPlace
    }

    @objc private func addSessionFromMenu(_ sender: NSMenuItem) {
        guard let req = sender.representedObject as? NewSessionRequest else { return }
        addSession(folderID: req.folderID, agent: req.agent, containerAgent: req.containerAgent, chat: req.chat, place: req.place)
    }

    /// The folder's menu: the other folders (recent roots) — picking one opens
    /// it in its own window (Obsidian-vault style).
    private func workspaceMenu() -> NSMenu {
        let menu = NSMenu()
        let current = controller.workspace.rootURL.standardizedFileURL.path

        // The current folder first, checked, as a header for context.
        let here = NSMenuItem(controller.workspace.rootURL.lastPathComponent, image: controller.rootProfile.menuImage())
        here.state = .on
        here.isEnabled = false
        menu.addItem(here)
        menu.addItem(NSMenuItem(window?.isFolderSettingsShown == true ? "Hide Folder Settings" : "Folder Settings…",
                                action: #selector(folderSettingsFromMenu), target: self,
                                symbol: "gearshape", key: ",", modifiers: [.command, .shift]))

        // Most recently opened folders (all of them live in the Open Workspace
        // browser, reachable via "See More…").
        let others = RootFolderStore.byRecency().filter { $0.path != current }
        if !others.isEmpty {
            menu.addItem(.separator())
            for profile in others.prefix(RecentRootsMenu.shortListCount) {
                menu.addItem(profile.menuItem(action: #selector(openRecentRoot(_:)), target: self))
            }
            menu.addItem(NSMenuItem(others.count > RecentRootsMenu.shortListCount
                                        ? "See More… (\(others.count))" : "See More…",
                                    action: #selector(seeMoreFromMenu), target: self, symbol: "ellipsis.circle", key: "o"))
        }

        menu.addItem(.separator())
        menu.addItem(NSMenuItem("Duplicate Window", action: #selector(duplicateWindowFromMenu), target: self,
                                symbol: "plus.square.on.square", key: "n", modifiers: [.command, .shift]))
        menu.addItem(NSMenuItem("Open Folder…", action: #selector(openFolderFromMenu), target: self,
                                symbol: "plus", key: "n", modifiers: [.command, .option]))

        return menu
    }

    @objc private func openRecentRoot(_ sender: NSMenuItem) {
        guard let root = sender.representedObject as? URL else { return }
        (NSApp.delegate as? AppDelegate)?.openWorkspace(root)
    }

    @objc private func folderSettingsFromMenu() { window?.toggleFolderSettings() }

    @objc private func openFolderFromMenu() {
        (NSApp.delegate as? AppDelegate)?.openFolder(nil)
    }

    @objc private func seeMoreFromMenu() {
        (NSApp.delegate as? AppDelegate)?.openWorkspaceBrowser(nil)
    }

    @objc private func duplicateWindowFromMenu() {
        (NSApp.delegate as? AppDelegate)?.duplicateWindow(nil)
    }

    /// Open (or focus) a terminal to the Mac host, rooted at the workspace
    /// folder. Kept open across re-clicks — one window per workspace.
    @objc func openHostTerminal() {
        if let existing = hostTerminal, existing.window != nil {
            existing.focus()
            return
        }
        let host = HostTerminalWindowController(root: controller.workspace.rootURL, theme: controller.theme, look: controller.$rootProfile)
        host.onClose = { [weak self] in self?.hostTerminal = nil }
        hostTerminal = host
        host.focus()
    }

    // Help ▸ Show Sandshell Log / Show sbx Daemon Log / Show Command Log / Status Debug Window.

    func openSandshellLog() { openInConsole(Log.fileURL) }

    func openCommandLog() {
        guard let url = CommandLog.shared.created() else { return NSSound.beep() }
        openInConsole(url)
    }

    func openDaemonLog() {
        let logURL = URL.homeDirectory.appending(
            path: "Library/Application Support/com.docker.sandboxes/sandboxes/sandboxd/daemon.log")
        openInConsole(logURL)
    }

    private func openInConsole(_ logURL: URL) {
        let consoleURL = URL(filePath: "/System/Applications/Utilities/Console.app", directoryHint: .isDirectory)
        if FileManager.default.fileExists(atPath: consoleURL.path(percentEncoded: false)) {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            Task {
                do { _ = try await NSWorkspace.shared.open([logURL], withApplicationAt: consoleURL, configuration: cfg) }
                catch {
                    Log.error(.app, "open Console failed: \(error.localizedDescription)")
                    NSWorkspace.shared.activateFileViewerSelecting([logURL])
                }
            }
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([logURL])
        }
    }

    private var statusDebugWindow: StatusDebugWindowController?

    func openStatusDebugWindow() {
        if statusDebugWindow == nil {
            statusDebugWindow = StatusDebugWindowController(controller: controller)
        }
        statusDebugWindow?.show()
    }

    /// The workspace window closed: its status window goes with it (it holds
    /// the workspace, whose `sbx` polling would otherwise outlive the window).
    func closeAuxiliaryWindows() {
        statusDebugWindow?.close()
        statusDebugWindow = nil
    }

    /// Sandshell Settings (⌘,).
    @objc func presentInspector() { SettingsWindowController.show(folder: controller) }

    // MARK: New Session menu

    /// The folder a new session should default into: the current selection's
    /// folder, else the workspace root.
    private func currentContextFolderID() -> UUID? {
        if case let .session(id) = controller.selection, let s = controller.session(id: id) { return s.folderID }
        return controller.rootFolder?.id ?? controller.folders.first?.id
    }

    @objc private func newSessionButtonClicked() {
        // No isBuilding gate: adding a Session record is app-level state,
        // independent of whether the container has finished coming up (⌘N/
        // newSessionInCurrentContext() already does this safely) — the button
        // used to disable itself during a build and silently swallow clicks,
        // which read as "the button doesn't work."
        newSessionMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: newSessionButton.bounds.height + 4),
                               in: newSessionButton)
    }

    /// The "+ New Session" menu, also popped by an empty pane's New Session:
    /// in the account shown, or `place`.
    func newSessionMenu() -> NSMenu {
        let menu = NSMenu()
        for item in newSessionMenuItems() { menu.addItem(item) }
        return menu
    }

    /// Shared "+ New Session" menu content. The top items are actions —
    /// New Claude / New Codex / New Shell in the current context's folder,
    /// plus shells joining an agent's sandbox — then "In Folder ▸" for picking
    /// (or adding) another working directory. (Search is the sidebar's field.)
    private func newSessionMenuItems() -> [NSMenuItem] {
        var items: [NSMenuItem] = []
        let place = controller.currentPlace
        // Say which section, with several to choose from.
        if controller.places.count > 1 {
            items.append(.sectionHeader(title: "\(controller.accountTitle(place).text) · \(place.runner.placeTitle)"))
        }
        let defaultFolder = currentContextFolderID()
        if let defaultFolder {
            // Say where "New …" lands only when there's a choice of folders.
            if controller.folders.count > 1, let folder = controller.folders.first(where: { $0.id == defaultFolder }) {
                items.append(.sectionHeader(title: "In \(controller.displayName(for: folder))"))
            }
            items.append(contentsOf: newSessionActions(folderID: defaultFolder, place: place))
            items.append(.separator())
        }
        items.append(NSMenuItem("In Folder", symbol: "folder", submenu: folderSubmenuItems(place: place)))
        return items
    }

    /// New chats, "New <Agent>" for the builtins + custom agents, and shells attached to an
    /// agent's sandbox — all in `folderID` and the section `place`. On this
    /// Mac: what runs there (custom agents are kits, for a sandbox).
    private func newSessionActions(folderID: UUID, place: AgentPlace) -> [NSMenuItem] {
        func action(_ title: String, _ icon: NSImage?, _ req: NewSessionRequest) -> NSMenuItem {
            NSMenuItem(title, action: #selector(addSessionFromMenu(_:)), target: self, image: icon, object: req)
        }
        func chats(_ agent: AgentKind) -> Bool {
            SbxCommand.supportsACP(agent) && WorkspaceController.canRun(agent, chat: true, in: place)
        }
        var items: [NSMenuItem] = []
        let custom = place.isMac ? [] : controller.customAgents
        var featured: [AgentKind] = [.claude, .codex, .gemini, .shell]
        if !featured.contains(controller.primaryAgent), controller.primaryAgent.isBuiltin {
            featured.insert(controller.primaryAgent, at: 0)
        }
        // Agents that can chat start as a chat (the default); each runs in its
        // own sandbox. The pane's Chat/Terminal switch flips it later.
        for agent in featured + custom {
            items.append(action("New \(agent.displayName)", agent.menuIcon,
                                NewSessionRequest(folderID: folderID, agent: agent, chat: chats(agent), place: place)))
        }
        let design = NSMenuItem("New Design Session") { [weak self] in self?.controller.newDesignSession(place: place) }
        design.image = NSImage(systemSymbolName: "paintpalette", accessibilityDescription: nil)
        items.append(design)
        items.append(NSMenuItem("In Terminal", symbol: "terminal", submenu: SbxCommand.acpAgents.filter(chats).map { agent in
            action("New \(agent.displayName) in Terminal", agent.menuIcon,
                   NewSessionRequest(folderID: folderID, agent: agent, place: place))
        }))
        let others = AgentKind.builtins.filter { !featured.contains($0) }
        if !others.isEmpty {
            items.append(NSMenuItem("Other Agents", symbol: "ellipsis.circle", submenu: others.map { agent in
                action("New \(agent.displayName)", agent.menuIcon,
                       NewSessionRequest(folderID: folderID, agent: agent, place: place))
            }))
        }
        if place.isMac { return items }
        items.append(.separator())
        for host in [AgentKind.claude, .codex] + custom {
            items.append(action("Shell in \(host.displayName) Sandbox", host.menuIcon,
                                NewSessionRequest(folderID: folderID, agent: .shell, containerAgent: host, place: place)))
        }
        return items
    }

    #if DEBUG
    /// Self-test access: the "+ New Session" menu's titles, submenu items as
    /// "Parent ▸ Child".
    func newSessionMenuTitles() -> [String] {
        func titles(_ items: [NSMenuItem], prefix: String) -> [String] {
            items.flatMap { item -> [String] in
                guard !item.isSeparatorItem else { return [] }
                let own = prefix + item.title
                return [own] + titles(item.submenu?.items ?? [], prefix: own + " ▸ ")
            }
        }
        return titles(newSessionMenuItems(), prefix: "")
    }
    #endif

    /// "In Folder ▸": each known folder opens the same New … actions there,
    /// plus ways to add another folder.
    private func folderSubmenuItems(place: AgentPlace) -> [NSMenuItem] {
        var items = controller.folders.map { folder in
            NSMenuItem(controller.displayName(for: folder), symbol: "folder",
                       submenu: newSessionActions(folderID: folder.id, place: place))
        }
        if !items.isEmpty { items.append(.separator()) }
        items.append(menuItem("Add Folder…", #selector(newFolderClicked)))
        items.append(menuItem("Choose Existing Folder…", #selector(addExistingFolderClicked)))
        return items
    }

    private func addSession(folderID: UUID, agent: AgentKind, containerAgent: AgentKind? = nil,
                            chat: Bool = false, place: AgentPlace) {
        if let session = controller.addSession(folderID: folderID, agent: agent, containerAgent: containerAgent, chat: chat,
                                               place: place, makeWorkdir: controller.newChatsWorkdir) {
            controller.selection = .session(session.id)
            applySelectionToOutline()
        }
    }

    /// Delete in the list closes the session rows picked there, and only those.
    /// Nothing picked (the filter hides the shown session) or only subagent
    /// or workflow rows: a beep — no session closes that the list doesn't
    /// show picked (⌘W closes the shown one).
    func closeSelectedSession() {
        let ids = selectedSessionIDs
        guard !ids.isEmpty else { return NSSound.beep() }
        controller.closeSessions(ids)
    }

    /// The selected sessions, in list order.
    var selectedSessionIDs: [UUID] {
        outline.selectedRowIndexes.compactMap { sessionID(atRow: $0) }
    }

    /// What a context menu at `row` acts on: the whole selection when the row
    /// is part of it, else just that row (Finder's rule).
    private func menuTargets(row: Int) -> [UUID] {
        guard let id = sessionID(atRow: row) else { return [] }
        return outline.selectedRowIndexes.contains(row) ? selectedSessionIDs : [id]
    }

    // MARK: Rename (Return, Session ▸ Rename…, the context menu)

    func beginRenameSelected() {
        guard case let .session(id) = controller.selection else { return }
        beginRename(id)
    }

    /// The row being renamed; reloads wait for it (see `reload`).
    private weak var renamingCell: SessionCellView?
    private var renamingID: UUID? { renamingCell.flatMap { $0.isRenaming ? $0.sessionID : nil } }

    func beginRename(_ id: UUID) {
        // Session ▸ Rename… with the sidebar hidden: show it, and edit once it's back.
        if let window = view.window?.windowController as? MainWindowController, window.isSidebarCollapsed {
            window.setSidebarCollapsed(false)
            return Self.afterEvent { [weak self] in self?.renameInRow(id) }
        }
        renameInRow(id)
    }

    private func renameInRow(_ id: UUID) {
        // The filter hides its row: clear it.
        if row(of: id) == nil, !searchQuery.isEmpty { searchField.clear() }
        guard let row = row(of: id) else { return }
        outline.scrollRowToVisible(row)
        guard let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? SessionCellView else { return }
        let editing = cell.beginRenaming { [weak self] name in
            guard let self else { return }
            self.renamingCell = nil
            // A rename usually ends with a click on another row: reloads put
            // off till now (and the rename's own) wait until that click is
            // handled, so it picks the row the person saw.
            self.endingRename = true
            if let name { self.controller.renameSession(id, to: name) }
            self.view.window?.makeFirstResponder(self.outline)
            Self.afterEvent { [weak self] in
                guard let self else { return }
                self.endingRename = false
                if self.pendingReload { self.reload() }
            }
        }
        if editing { renamingCell = cell }
    }

    // MARK: Copy

    /// ⌘C: each selected session as "name — folder path", one per line (a drag
    /// carries the folder path alone).
    @objc func copy(_ sender: Any?) {
        guard !selectedSessionIDs.isEmpty else { return NSSound.beep() }
        writeSelection(to: .general)
    }

    func writeSelection(to pb: NSPasteboard) {
        pb.clearContents()
        pb.setString(pasteboardText(selectedSessionIDs), forType: .string)
    }

    #if DEBUG
    func debugSelect(_ ids: [UUID]) {
        outline.selectRowIndexes(IndexSet(ids.compactMap { row(of: $0) }), byExtendingSelection: false)
    }
    func debugFilter(_ text: String) { searchField.debugSetText(text) }
    func debugCell(_ id: UUID) -> SessionCellView? {
        row(of: id).flatMap { outline.view(atColumn: 0, row: $0, makeIfNecessary: true) as? SessionCellView }
    }
    /// A session's subagents row, when it has one.
    func debugSummaryCell(_ id: UUID) -> SubagentSummaryCellView? {
        rows.firstIndex(of: .summary(id)).flatMap { outline.view(atColumn: 0, row: $0, makeIfNecessary: true) as? SubagentSummaryCellView }
    }
    /// Self-test: what dragging `id`'s row carries, on a pasteboard of its own.
    func debugDragPasteboard(_ id: UUID) -> NSPasteboard? {
        guard let row = row(of: id), let item = tableView(outline, pasteboardWriterForRow: row) else { return nil }
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("sandshell-selftest-drag-\(UUID().uuidString)"))
        pasteboard.clearContents()
        pasteboard.writeObjects([item])
        return pasteboard
    }
    /// The row of a chat, or of one of its apps.
    func debugAppCell(_ id: Row.ID) -> SidebarAppCellView? {
        rows.firstIndex { $0.id == id }.flatMap { outline.view(atColumn: 0, row: $0, makeIfNecessary: true) as? SidebarAppCellView }
    }
    func debugAppRowView(_ id: Row.ID) -> SidebarRowView? {
        rows.firstIndex { $0.id == id }.flatMap { outline.rowView(atRow: $0, makeIfNecessary: true) as? SidebarRowView }
    }
    func debugRowView(_ id: UUID) -> SidebarRowView? {
        row(of: id).flatMap { outline.rowView(atRow: $0, makeIfNecessary: true) as? SidebarRowView }
    }
    /// A row's height, without the 1 pt between rows.
    func debugRowHeight(_ id: UUID) -> CGFloat? {
        row(of: id).map { outline.rect(ofRow: $0).height - outline.intercellSpacing.height }
    }
    /// Click the subagents row (as a click would, once the event is over).
    func debugClickSummary(_ id: UUID) { summaryClicked(id) }
    var debugPalette: SidebarPalette { palette }
    func debugDoubleClick(_ id: UUID) { row(of: id).map { doubleClicked(row: $0) } }
    var debugSearchHint: String? { searchField.hintText }
    #endif

    private func pasteboardText(_ ids: [UUID]) -> String {
        ids.compactMap { controller.session(id: $0) }
            .map { "\(controller.displayName(of: $0)) — \($0.workdir)" }
            .joined(separator: "\n")
    }

    /// Edit ▸ Find ▸ Filter Sessions (⌥⌘F): the sidebar's filter field.
    func focusFilter() {
        if let item = (view.window?.windowController as? MainWindowController), item.isSidebarCollapsed {
            item.setSidebarCollapsed(false)
        }
        searchField.focus()
    }

    // MARK: Context menu — Drops

    private func dropsSubmenuItem(for folderID: UUID) -> NSMenuItem {
        NSMenuItem("Drops", submenu: [
            menuItem("Show Changed Files in Finder", #selector(contextShowChangedDrops), object: folderID),
            menuItem("Open Terminal to Changed Files", #selector(contextOpenTerminalToDrops), object: folderID),
        ])
    }

    @objc private func contextShowChangedDrops(_ sender: NSMenuItem) {
        guard let stagingDir = exportChangedDrops(sender) else { return }
        NSWorkspace.shared.open(stagingDir)
    }

    /// Copy the folder's changed drops out to its staging folder (saying so
    /// when there are none or it fails); the staging folder, or nil.
    private func exportChangedDrops(_ sender: NSMenuItem) -> URL? {
        guard let folderID = sender.representedObject as? UUID,
              let folder = controller.folder(id: folderID) else { return nil }
        let (dropDir, stagingDir) = dropsPaths(for: folder)
        let changed = DropsScanner.scan(dropDir: dropDir)
        guard !changed.isEmpty else {
            Alerts.inform("No Modified Files", "All files in .sbx/drops are unchanged since they were dropped.")
            return nil
        }
        do {
            try DropsScanner.export(changed, from: dropDir, to: stagingDir)
            return stagingDir
        } catch {
            Alerts.inform("Export Failed", error.localizedDescription, style: .warning)
            return nil
        }
    }

    @objc private func contextOpenTerminalToDrops(_ sender: NSMenuItem) {
        guard let stagingDir = exportChangedDrops(sender) else { return }
        let term = HostTerminalWindowController(root: stagingDir, theme: controller.theme, look: controller.$rootProfile)
        term.onClose = { [weak self] in self?.dropsTerminal = nil }
        dropsTerminal = term
        term.focus()
    }

    /// Returns (.sbx/drops, .sbx/drops-changed-<timestamp>) for a folder.
    private func dropsPaths(for folder: Folder) -> (URL, URL) {
        let sbx = controller.folderURL(for: folder).appending(path: ".sbx", directoryHint: .isDirectory)
        let drops = sbx.appending(path: "drops", directoryHint: .isDirectory)
        let staging = sbx.appending(path: "drops-changed-\(Int(Date.now.timeIntervalSince1970))",
                                    directoryHint: .isDirectory)
        return (drops, staging)
    }

    // MARK: Context menu

    /// Color ▸ the colors, the session's checked, the deeper ones apart.
    private func colorItem(_ session: Session) -> NSMenuItem {
        let rows = DesignColor.rows.map { colorItems($0, session) }
        return NSMenuItem("Color", submenu: Array(rows.joined(separator: [.separator()])))
    }

    private func colorItems(_ colors: [DesignColor], _ session: Session) -> [NSMenuItem] {
        colors.map { color in
            let item = NSMenuItem(color.title) { [weak self] in
                guard let self, let now = self.controller.session(id: session.id) else { return }
                self.controller.setLook(now.id, color: color, icon: now.icon)
            }
            item.image = Self.swatch(color.color)
            item.state = color == session.badgeTint ? .on : .off
            return item
        }
    }

    /// Under its badge: its color, and a symbol, letter or number for it.
    /// (At the list, not the row: picking one draws the row again.)
    func showLook(of id: UUID) {
        guard let row = row(of: id), let session = controller.session(id: id),
              let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? SessionCellView else { return }
        NSPopover.toggle(&lookPopover, below: outline, rect: outline.convert(cell.badgeRect, from: cell)) {
            .hosting(SessionLookView(session) { [weak self] color, icon in
                self?.controller.setLook(id, color: color, icon: icon)
            })
        }
    }

    /// A menu's color swatch: a filled circle.
    static func swatch(_ color: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 12, height: 12), flipped: false) { rect in
            color.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5)).fill()
            return true
        }
    }

    private func contextMenu(forRow clicked: Int) -> NSMenu? {
        let menu = NSMenu()
        // (A chat's row: its session's.)
        let row = rows.indices.contains(clicked) ? chatSession(atRow: clicked).flatMap(self.row(of:)) ?? clicked : clicked
        if let info = subagent(atRow: row) { return subagentMenu(info) }
        if let wf = workflow(atRow: row) { return workflowMenu(wf.run, in: wf.session) }
        if rows.indices.contains(row) {
            switch rows[row] {
            case .account(let place): return window?.sectionMenu(place)
            case .files: return nil
            default: break
            }
        }
        if let (id, canvas) = canvas(atRow: row) { return appMenu(canvas.ref, of: id) }
        if let (id, browser) = browser(atRow: row) { return appMenu(browser.ref, of: id) }
        if moreCanvases(atRow: row) != nil { return nil }
        if let id = summarySession(atRow: row) {
            let hidden = hiddenFinishedCount(of: id)
            if revealedFinished.contains(id) {
                menu.addItem(NSMenuItem("Hide Finished") { [weak self] in self?.setShowsFinished(false, of: id) })
            } else if hidden > 0 {
                menu.addItem(NSMenuItem("Show \(hidden) Finished") { [weak self] in self?.setShowsFinished(true, of: id) })
            }
            return menu.items.isEmpty ? nil : menu
        }
        guard let id = sessionID(atRow: row), let session = controller.session(id: id) else {
            // Empty-area click: offer the same menu as the "+" button.
            for item in newSessionMenuItems() { menu.addItem(item) }
            return menu
        }
        let targets = menuTargets(row: row)
        if targets.count > 1 {
            menu.addItem(menuItem("Close \(targets.count) Sessions", #selector(contextCloseSessions), object: targets))
            menu.addItem(menuItem("Copy \(targets.count) Sessions", #selector(contextCopy), object: targets))
            return menu
        }
        let boardSession = session.id
        if let title = controller.appsTitle(of: boardSession) {
            menu.addItem(NSMenuItem(title, symbol: "rectangle.split.2x1") { [weak self] in self?.window?.paneTree?.toggleApps(of: boardSession) })
        }
        menu.addItem(NSMenuItem("New Canvas", symbol: "paintpalette") { [weak self] in self?.window?.paneTree?.newCanvas(for: boardSession) })
        menu.addItem(.separator())
        menu.addItem(colorItem(session))
        menu.addItem(NSMenuItem("Icon…") { [weak self] in self?.showLook(of: boardSession) })
        menu.addItem(menuItem("Rename…", #selector(contextRename), object: session.id))
        menu.addItem(menuItem("Close Session", #selector(contextCloseSession), object: session.id))
        menu.addItem(.separator())
        if SbxCommand.supportsACP(session.agent) {
            menu.addItem(menuItem(session.isChat ? "Show as Terminal" : "Show as Chat",
                                  #selector(contextToggleChat), object: session.id))
        }
        for item in window?.moveItems(for: boardSession) ?? [] { menu.addItem(item) }
        menu.addItem(menuItem("Reveal in Finder", #selector(contextReveal), object: session.id))
        menu.addItem(menuItem("Copy", #selector(contextCopy), object: [session.id]))
        menu.addItem(.separator())
        menu.addItem(dropsSubmenuItem(for: session.folderID))
        return menu
    }

    /// Same conversation, other surface: the detail pane swaps terminal ⇄ chat
    /// and resumes the transcript in the new one.
    @objc private func contextToggleChat(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID, let session = controller.session(id: id) else { return }
        controller.setChat(id, !session.isChat)
        controller.selection = .session(id)
    }

    /// A workflow row's menu.
    private func workflowMenu(_ run: WorkflowRun, in session: UUID) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(NSMenuItem("Open Workflow") { [weak self] in self?.openWorkflow(run, in: session) })
        menu.addItem(NSMenuItem("Reveal Run in Finder") { NSWorkspace.shared.activateFileViewerSelecting([run.dir]) })
        menu.addItem(.separator())
        menu.addItem(NSMenuItem("Hide Subagents and Workflows") { [weak self] in self?.setShowsSubagents(false, of: session) })
        return menu
    }

    /// A subagent row's menu.
    private func subagentMenu(_ info: SubagentInfo) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(NSMenuItem("Open Transcript") { [weak self] in
            guard let self else { return }
            SubagentWindowController.show(info, workspace: self.controller)
        })
        menu.addItem(NSMenuItem("Reveal Transcript in Finder") { NSWorkspace.shared.activateFileViewerSelecting([info.transcript]) })
        menu.addItem(NSMenuItem("Copy Description") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(info.title, forType: .string)
        })
        menu.addItem(.separator())
        menu.addItem(NSMenuItem("Hide Subagents") { [weak self] in self?.setShowsSubagents(false, of: info.sessionID) })
        return menu
    }

    private func menuItem(_ title: String, _ action: Selector, object: Any? = nil) -> NSMenuItem {
        NSMenuItem(title, action: action, target: self, object: object)
    }

    @objc private func contextCloseSession(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? UUID { controller.closeSession(id) }
    }

    @objc private func contextCloseSessions(_ sender: NSMenuItem) {
        if let ids = sender.representedObject as? [UUID] { controller.closeSessions(ids) }
    }

    @objc private func contextRename(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? UUID { beginRename(id) }
    }

    @objc private func contextReveal(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID, let s = controller.session(id: id) else { return }
        if !NSWorkspace.shared.open(URL(filePath: s.workdir, directoryHint: .isDirectory)) {
            Alerts.inform("Folder Not Found", "\(s.workdir.tildeAbbreviated) no longer exists.", style: .warning)
        }
    }

    @objc private func contextCopy(_ sender: NSMenuItem) {
        guard let ids = sender.representedObject as? [UUID] else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(pasteboardText(ids), forType: .string)
    }

    /// A row's close button.
    func closeSessionFromRow(_ id: UUID) { controller.closeSession(id) }
}

// MARK: - Data source

extension SidebarListController: NSTableViewDataSource {
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    /// A session row drags out as a session, an app's as that app (`DeskItem`).
    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        if let info = subagent(atRow: row) { return info.transcript as NSURL }   // its transcript, as a file
        if workflow(atRow: row) != nil { return nil }
        // An app's row: that app, to a place on the desk.
        if let (id, canvas) = canvas(atRow: row) { return DeskItem.app(canvas.ref, of: id).pasteboardItem }
        if let (id, browser) = browser(atRow: row) { return DeskItem.app(browser.ref, of: id).pasteboardItem }
        guard let id = sessionID(atRow: row) ?? chatSession(atRow: row) else { return nil }
        let item = DeskItem.session(id).pasteboardItem
        // Out of the app: its folder's path as text (Terminal, TextEdit…). Not
        // a file URL, which a Finder drop would take as "copy the project".
        if let s = controller.session(id: id) { item.setString(s.workdir, forType: .string) }
        return item
    }

    /// The desk names its places while something's on its way to one.
    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint,
                   forRowIndexes rowIndexes: IndexSet) {
        if DeskItem(session.draggingPasteboard) != nil { window?.paneTree?.deskDragBegan() }
    }
    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint,
                   operation: NSDragOperation) {
        window?.paneTree?.deskDragEnded()
    }

    func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int) -> String? {
        subagent(atRow: row)?.title ?? workflow(atRow: row)?.run.name ?? sessionID(atRow: row).flatMap { controller.displayName($0) }
    }

    /// Files dragged onto a session row attach to that session (chat: as
    /// attachments; terminal: as sandbox-readable paths).
    func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int,
                   proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
        if info.draggingSource as? NSTableView === tableView {
            guard movesSessions, !draggedSessions(info).isEmpty else { return [] }
            tableView.setDropRow(Self.gap(proposed: row, above: dropOperation == .above, in: rows, nested: nestedForkIDs), dropOperation: .above)
            return .move
        }
        guard !displayedSessionIDs.isEmpty,
              info.draggingPasteboard.canReadObject(forClasses: [NSURL.self],
                                                    options: [.urlReadingFileURLsOnly: true]) else { return [] }
        let pointer = tableView.row(at: tableView.convert(info.draggingLocation, from: nil))
        tableView.setDropRow(Self.dropRow(proposed: row, between: dropOperation == .above, pointer: pointer, in: rows),
                             dropOperation: .on)
        return .copy
    }

    /// The session row a file drop lands on. Near a row's edge the table
    /// proposes the gap ("above" the next row): that's the row under the
    /// pointer (else the one above the gap). A subagent or workflow row's drop
    /// goes to its session.
    nonisolated static func dropRow(proposed row: Int, between: Bool, pointer: Int, in rows: [Row]) -> Int {
        var target = min(max(between ? (pointer >= 0 ? pointer : row - 1) : row, 0), rows.count - 1)
        // A heading: the first session under it (past the last one: the last).
        if rows.indices.contains(target), rows[target].sessionID == nil {
            target = rows[target...].firstIndex { $0.sessionID != nil } ?? rows.lastIndex { $0.sessionID != nil } ?? target
        }
        guard rows.indices.contains(target) else { return target }
        return rows[target].sessionID.flatMap { rows.firstIndex(of: .session($0)) } ?? target
    }

    /// Sessions stay where you put them, unless they're sorted by activity (or
    /// the list is a search's).
    private var movesSessions: Bool { !SidebarSorting.byActivity && searchQuery.isEmpty }

    private func draggedSessions(_ info: NSDraggingInfo) -> [UUID] {
        (info.draggingPasteboard.pasteboardItems ?? []).compactMap { $0.string(forType: .sandshellSession).flatMap(UUID.init(uuidString:)) }
    }

    /// The nearest gap between sessions (their forks and what's under them stay
    /// with them): the row that would follow, or past the last.
    nonisolated static func gap(proposed row: Int, above: Bool, in rows: [Row], nested: Set<UUID>) -> Int {
        let starts = rows.indices.filter { if case .session(let id) = rows[$0] { !nested.contains(id) } else { false } }
        let pointer = above ? row * 2 : row * 2 + 1   // (in half rows)
        return (starts + [rows.count]).min { abs($0 * 2 - pointer) < abs($1 * 2 - pointer) } ?? rows.count
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int,
                   dropOperation: NSTableView.DropOperation) -> Bool {
        if info.draggingSource as? NSTableView === tableView {
            let ids = draggedSessions(info)
            guard movesSessions, !ids.isEmpty else { return false }
            controller.moveSessions(ids, before: sessionID(atRow: row), after: rows.prefix(max(row, 0)).last?.sessionID)
            return true
        }
        guard let id = sessionID(atRow: row),
              let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                             options: [.urlReadingFileURLsOnly: true]) as? [URL],
              !urls.isEmpty else { return false }
        onDropFiles?(id, urls)
        return true
    }
}

// MARK: - Delegate (cells, selection)

extension SidebarListController: NSTableViewDelegate {
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        // A heading has no fill of its own.
        if rows.indices.contains(row), rows[row].isHeading { return NSTableRowView() }
        let view = SidebarRowView(palette: palette)
        let id = rows.indices.contains(row) ? rows[row].sessionID : nil
        if sessionID(atRow: row) != nil {
            // A fork listed under its source: on the rail, indented.
            view.indent = nest(id)
            view.rails = nest(id) > 0 ? [SidebarMetrics.railX] : []
        } else {
            // What's under a name hangs from its rail (a fork's: from both).
            view.indent = SidebarMetrics.childIndent + nest(id)
            view.rails = (nest(id) > 0 ? [SidebarMetrics.railX] : []) + [SidebarMetrics.railX + nest(id)]
        }
        if rows.indices.contains(row) { dress(view, row: row, here: hereRow) }
        return view
    }

    /// How much further in a fork listed under its source is, and what's under it.
    private func nest(_ id: UUID?) -> CGFloat { id.map(nestedForkIDs.contains) == true ? SidebarMetrics.childIndent : 0 }

    /// The density, read once per reload's worth of rows.
    var density: SidebarDensity { controller.theme.sidebarRows }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        if rows.indices.contains(row) {
            if rows[row].isHeading { return SidebarMetrics.headingRowHeight }
            if rows[row].isApp { return SidebarMetrics.appRowHeight }
        }
        if summarySession(atRow: row) != nil { return SidebarMetrics.summaryRowHeight }
        guard let id = sessionID(atRow: row) else { return SidebarMetrics.childRowHeight }
        let card = card(id)
        rowCardShapes[id] = card?.shape ?? []
        return density.sessionRowHeight(card: card)
    }

    /// A row's first instruction, when its title isn't it (its tooltip).
    private func instruction(_ id: UUID) -> String? {
        guard let s = controller.session(id: id) else { return nil }
        return SessionRowStatus.instruction(displayName: controller.displayName(of: s), firstPrompt: s.firstPrompt)
    }

    /// The subagents row isn't picked (a click toggles what it sums up), nor an
    /// app (a click shows it; its chat stays picked), nor a heading.
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        rows.indices.contains(row) && !rows[row].isApp && !rows[row].isHeading && summarySession(atRow: row) == nil
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let palette = self.palette
        if rows.indices.contains(row) {
            switch rows[row] {
            case .account(let place):
                let section = section(place)
                return SidebarHeadingCellView("\(section.account.text) · \(place.runner.placeTitle)",
                                              id: "sidebar-search-account", palette: palette)
            default: break
            }
        }
        if let app = app(atRow: row) {
            let cell = SidebarAppCellView(app, nested: nest(rows[row].sessionID), palette: palette), id = rows[row].id
            cell.onClose = { [weak self] in
                guard let self, let row = self.rows.firstIndex(where: { $0.id == id }) else { return }
                self.putAway(row: row)
            }
            cell.onOpen = { [weak self] in self?.pressApp(id) }
            cell.onLayout = { [weak self] anchor in
                guard let self, let row = self.rows.first(where: { $0.id == id }) else { return }
                let menu = NSMenu()
                menu.items = self.layoutItems(for: row)
                menu.popUp(below: anchor)
            }
            return cell
        }
        if let id = summarySession(atRow: row) {
            return SubagentSummaryCellView(summary(of: id), expanded: childRowsShown(of: id), nested: nest(id), palette: palette)
        }
        if let info = subagent(atRow: row) { return SubagentCellView(info, nested: nest(info.sessionID), palette: palette) }
        if let wf = workflow(atRow: row) {
            let task = controller.backgroundTasks[wf.session]?.first { $0.runID == wf.run.id }
            return SubagentCellView(workflow: wf.run, task: task, nested: nest(wf.session), palette: palette)
        }
        guard let id = sessionID(atRow: row), let session = controller.session(id: id) else { return nil }
        let cell = SessionCellView(owner: self, palette: palette)
        cell.sessionID = id
        cell.configure(session, name: controller.displayName(of: session), instruction: instruction(id),
                       density: density, nested: nestedForkIDs.contains(id), status: status(id), time: timeText(id),
                       selected: isSelected(id), live: controller.runtime(id)?.isLive == true, card: card(id), fold: fold(id))
        cell.setDrawing(controller.drawingSessions.contains(id))
        return cell
    }

    /// An app's row pressed from VoiceOver: what a click does.
    private func pressApp(_ id: Row.ID) {
        guard let row = rows.first(where: { $0.id == id }) else { return }
        switch row {
        case .canvas(let session, let canvas): appClicked(canvas.ref, of: session, alone: false)
        case .browser(let session, let browser): appClicked(browser.ref, of: session, alone: false)
        case .files(let session): filesClicked(session)
        case .chat(let session): chatClicked(session)
        case .moreCanvases(let session, let hidden):
            if hidden > 0 { showsAllCanvases.insert(session) } else { showsAllCanvases.remove(session) }
            reloadAfterEvent()
        default: break
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !reloading, !settingSelection else { return }
        defer { refreshRowFills() }
        let picked = outline.selectedRowIndexes
        // Nothing picked (a click below the rows): the shown session stays
        // picked. The app reads no selection as "no session" (⌘W would close
        // the window while a pane still shows it).
        if picked.isEmpty {
            guard let id = shownSession, let row = row(of: id) else { return }
            settingSelection = true
            defer { settingSelection = false }
            outline.selectRowIndexes([row], byExtendingSelection: false)
            outline.rowView(atRow: row, makeIfNecessary: false)?.needsDisplay = true
            return
        }
        let shown = Self.shownSession(picked: picked, last: outline.selectedRow, clicked: rowClickedNow,
                                      shown: shownSession, in: rows)
        let newSelection = shown.map { SidebarSelection.session($0) }
        if controller.selection != newSelection { controller.selection = newSelection }
    }

    /// The row a plain or ⌘-click in the list is on, while the selection
    /// changes for it; nil for keys (⌘A, arrows) and ⇧-clicks.
    private var rowClickedNow: Int? {
        guard let event = NSApp.currentEvent, event.window === outline.window,
              event.type == .leftMouseDown || event.type == .leftMouseUp,
              !event.modifierFlags.contains(.shift) else { return nil }
        let row = outline.row(at: outline.convert(event.locationInWindow, from: nil))
        return row >= 0 ? row : nil
    }

    /// The session the detail shows for what's picked (a subagent or workflow
    /// row stands for its session). A click that picks a row shows it. Else —
    /// ⇧-extension, ⌘A, a ⌘-click that unpicks another row — the one already
    /// shown stays while it (or a row under it) is still picked; failing
    /// that, the last row picked.
    nonisolated static func shownSession(picked: IndexSet, last: Int, clicked: Int?, shown: UUID?,
                                         in rows: [Row]) -> UUID? {
        func session(_ row: Int) -> UUID? { rows.indices.contains(row) ? rows[row].sessionID : nil }
        if let clicked, picked.contains(clicked) { return session(clicked) }
        if picked.count > 1, let shown, picked.contains(where: { session($0) == shown }) { return shown }
        return session(last)
    }
}


func compactWorkTime(_ seconds: TimeInterval) -> String? { Format.compactWorkTime(seconds) }
func formatWorkTime(_ seconds: TimeInterval) -> String { Format.workTime(seconds) }


extension SidebarListController: NSMenuItemValidation {
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(copy(_:)) { return !selectedSessionIDs.isEmpty }
        return true
    }
}

extension SubagentInfo {
    /// As its sidebar row shows it: a running one just says "Working", so the
    /// writes its transcript gets all the time don't change it.
    var asShown: SubagentInfo {
        var shown = self
        if isRunning { shown.lastWrite = .distantPast }
        return shown
    }
}

extension WorkflowRun {
    /// As its sidebar row shows it: name, phases with how many of their agents
    /// are done, agent count — and when it last wrote, once its agents have
    /// settled. Its agents' tokens, models and writes, which change all the
    /// time while it runs, don't show.
    var asShown: WorkflowRun {
        WorkflowRun(id: id, dir: dir, name: name, summary: summary, phases: phases,
                    agents: agents.map { agent in
                        var shown = agent
                        shown.model = nil
                        shown.tokens = 0
                        shown.lastWrite = nil
                        return shown
                    },
                    startedAt: startedAt, lastWrite: agentsSettled ? lastWrite : nil)
    }
}


