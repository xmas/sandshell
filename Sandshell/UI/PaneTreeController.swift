import AppKit
import Combine

/// Something on its way to a place on the desk: a session, or one of a chat's
/// apps, dragged from the sidebar or (an app) by its title bar.
nonisolated enum DeskItem: Equatable {
    case session(UUID)
    case app(CanvasRef, of: UUID)

    private struct App: Codable { var chat: UUID; var ref: CanvasRef }

    init?(_ pasteboard: NSPasteboard) {
        if let data = pasteboard.data(forType: .sandshellApp), let app = try? JSONDecoder().decode(App.self, from: data) {
            self = .app(app.ref, of: app.chat)
        } else if let id = pasteboard.string(forType: .sandshellSession).flatMap(UUID.init(uuidString:)) {
            self = .session(id)
        } else { return nil }
    }

    var pasteboardItem: NSPasteboardItem {
        let item = NSPasteboardItem()
        switch self {
        case .session(let id): item.setString(id.uuidString, forType: .sandshellSession)
        case .app(let ref, let chat):
            if let data = try? JSONEncoder().encode(App(chat: chat, ref: ref)) { item.setData(data, forType: .sandshellApp) }
        }
        return item
    }

    var chat: UUID { switch self { case .session(let id): id; case .app(_, let id): id } }
}

extension NSPasteboard.PasteboardType {
    static let sandshellSession = NSPasteboard.PasteboardType("com.xmas.sandshell.session")
    static let sandshellApp = NSPasteboard.PasteboardType("com.xmas.sandshell.app")
    /// What the desk takes (`DeskItem`).
    static let deskItems: [NSPasteboard.PasteboardType] = [.sandshellSession, .sandshellApp]
}

/// The window's detail area as a tree of split panes. Each leaf is a
/// `TerminalStackController` showing one session from the shared
/// `SessionSurfaces` (or nothing yet), or one of its apps (a canvas, a
/// browser); splits are native NSSplitViews (draggable dividers), nested
/// either way. Each pane is a card on the desk (`DeskView`), which shows
/// between and around them; the one an agent is using has a light behind it.
/// Files is never a pane — it's the window's trailing sidebar. The focused pane follows the sidebar selection;
/// the layout (structure, sessions, divider fractions) is saved per window.
@MainActor
final class PaneTreeController: NSViewController, NSSplitViewDelegate {
    /// Split orientation: `.horizontal` = side by side (vertical divider).
    enum Axis: String, Codable { case horizontal, vertical }

    /// Layout tree.
    final class Node {
        enum Kind { case leaf(TerminalStackController), split(Axis, [Node]) }
        var kind: Kind
        weak var parent: Node?
        /// Children's share of the split (sums to 1), kept across rebuilds.
        var fractions: [CGFloat] = []
        init(_ kind: Kind) { self.kind = kind }
        var pane: TerminalStackController? { if case .leaf(let p) = kind { p } else { nil } }
        var children: [Node] { if case .split(_, let c) = kind { c } else { [] } }
    }

    // Window API (same as the old single detail pane).
    var onChromeChange: ((TerminalStackController.Chrome?) -> Void)?
    var onStatusChange: ((String, Bool) -> Void)?
    /// A pane's branch crumb: show the window's Files sidebar (just the changes, or all).
    var onShowFiles: ((_ changesOnly: Bool) -> Void)?
    /// A file link in a pane's chat: open it in the window's Files sidebar (at a line).
    var onOpenFile: ((URL, Int?) -> Void)?
    /// The window's sidebar and Files toggles, on the strips at its top corners.
    var onToggleSidebar: (() -> Void)?
    var onToggleFiles: (() -> Void)?
    /// The sidebar is hidden: the top-left strip makes room for the traffic
    /// lights and carries the sidebar's toggle.
    var sidebarHidden = false { didSet { if sidebarHidden != oldValue { updateWindowCorners() } } }
    /// The slim rail shows in its place (`RailHostController`).
    var railShown = false { didSet { if railShown != oldValue { updateWindowCorners() } } }
    /// The sidebar's toggle is in the tabs' row: no strip carries it.
    var isUnderTabRow = false { didSet { if isUnderTabRow != oldValue { updateWindowCorners() } } }
    /// The window has macOS's tab bar: the traffic lights are above it, not on a card.
    var tabBarShown = false { didSet { if tabBarShown != oldValue { updateWindowCorners() } } }
    /// Files shows: the top-right strip's toggle is pressed.
    var filesShown = false { didSet { if filesShown != oldValue { updateWindowCorners() } } }

    private let controller: WorkspaceController
    let surfaces: SessionSurfaces
    private var root: Node!
    private(set) var focused: TerminalStackController!
    private var cancellables: Set<AnyCancellable> = []
    private var clickMonitor: Any?
    private let container = PaneDropContainer()
    /// The layout save waiting out its debounce (`scheduleSave`).
    private var saveTask: Task<Void, Never>?
    /// Where this window's layout is saved (see `layoutKey(root:instanceIndex:)`).
    let layoutKey: String
    /// Whether the window opens on its saved layout (a Duplicate Window starts
    /// with one fresh pane instead).
    private let restoresLayout: Bool
    /// The window closed and its layout was dropped (`forgetLayout`): a save
    /// still pending mustn't write it back.
    private var layoutForgotten = false

    /// The layout's defaults key for window `instanceIndex` on `root`: each
    /// window on a folder keeps its own (index 0 the legacy per-folder key).
    nonisolated static func layoutKey(root: URL, instanceIndex: Int) -> String {
        "paneLayout:" + MainWindowController.windowName(root.standardizedFileURL.path, instanceIndex: instanceIndex)
    }

    init(controller: WorkspaceController, instanceIndex: Int = 0, restoresLayout: Bool = true) {
        self.controller = controller
        self.surfaces = SessionSurfaces(controller: controller)
        self.layoutKey = Self.layoutKey(root: controller.rootURL, instanceIndex: instanceIndex)
        self.restoresLayout = restoresLayout
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    var panes: [TerminalStackController] { leaves(root).compactMap(\.pane) }

    override func loadView() {
        container.onDragUpdate = { [weak self] info in self?.dragUpdated(info) ?? [] }
        container.onDragEnd = { [weak self] in self?.dropOverlay.shown = nil }
        container.onDrop = { [weak self] info in self?.performDrop(info) ?? false }
        container.registerForDraggedTypes(NSPasteboard.PasteboardType.deskItems)
        dropOverlay.onDragUpdate = container.onDragUpdate
        dropOverlay.onDrop = container.onDrop
        // (One from another window on the folder: it isn't told when that ends.)
        dropOverlay.onDragExit = { [weak self] in if self?.draggingOurs == false { self?.deskDragEnded() } }
        dropOverlay.isHidden = true
        container.onLayout = { [weak self] in
            self?.placeCards()
            self?.updateDeskSoon()
        }
        deskView.frame = container.bounds
        deskView.autoresizingMask = [.width, .height]
        deskView.ground.colors = controller.desk
        if deskHost == nil { container.addSubview(deskView) }
        view = container

        surfaces.paneShowing = { [weak self] id in self?.panes.first { $0.shownSession == id } }
        surfaces.onTerminalExit = { [weak self] id in
            self?.panes.filter { $0.shownSession == id }.forEach { $0.terminalRuntimeDidExit(id) }
        }
        surfaces.onLaunched = { [weak self] id in
            self?.panes.filter { $0.shownSession == id }.forEach { $0.refresh() }
        }
        surfaces.onChatAgentExit = { [weak self] id in
            self?.panes.first { $0.shownSession == id }?.chatAgentExited(id)
        }
        surfaces.onChatSettled = { [weak self] id in self?.adoptDrawnBoards(of: id) }
        root = (restoresLayout ? restoreLayout() : nil) ?? Node(.leaf(makePane()))
        // Focus the pane holding the selected session, if the layout has it.
        if case .session(let id)? = controller.selection, let holder = panes.first(where: { $0.shownSession == id }) {
            focused = holder
        } else {
            focused = panes.first(where: { $0.shownSession != nil }) ?? panes.first
            // The sidebar selects what the restored pane shows (not something off screen).
            if let id = focused.shownSession { controller.selection = .session(id) }
        }
        // Which app was the large one isn't saved; where it was is.
        if arrangement?.layout == .focus, let id = panes.first(where: { $0.shownSession != nil })?.shownSession {
            largeApp = apps(of: id).first
        }
        rebuild()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        controller.$selection.sink { [weak self] sel in self?.selectionChanged(sel) }.store(in: &cancellables)
        // A canvas ticked, closed or put away (here or in another window), a color picked: panes follow.
        controller.$revision.dropFirst().sink { [weak self] _ in
            self?.syncCanvases()
            self?.updateDesk()
        }.store(in: &cancellables)
        syncCanvases()
        // The light follows the work: a canvas being drawn, a browser being used.
        controller.$drawingCanvases.dropFirst().removeDuplicates().sink { [weak self] _ in self?.updateDesk() }
            .store(in: &cancellables)
        controller.$browsers.dropFirst().removeDuplicates().sink { [weak self] _ in self?.updateDesk() }
            .store(in: &cancellables)
        controller.theme.$colors.dropFirst().sink { [weak self] _ in self?.updateDesk() }.store(in: &cancellables)
        controller.$rootProfile.dropFirst().sink { [weak self] _ in self?.updateDesk() }.store(in: &cancellables)
        // Clicking anywhere in a pane focuses it.
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, let window = self.view.window, event.window === window else { return event }
            // The toolbar/titlebar is its own area (panes extend up under it):
            // a click there never moves pane focus.
            guard window.contentLayoutRect.contains(event.locationInWindow) else { return event }
            let point = self.view.convert(event.locationInWindow, from: nil)
            if let pane = self.panes.first(where: { $0.view.convert($0.view.bounds, to: self.view).contains(point) }),
               pane !== self.focused {
                self.focus(pane)
            }
            return event
        }
    }

    // MARK: Panes

    /// The sidebar's "+ New Session" menu, for an empty pane's New Session.
    var newSessionMenu: (() -> NSMenu?)?

    private func makePane() -> TerminalStackController {
        let pane = TerminalStackController(controller: controller, surfaces: surfaces)
        pane.onChromeChange = { [weak self, weak pane] chrome in
            if let self, pane === self.toolbarPane { self.onChromeChange?(chrome) }
        }
        pane.onStatusChange = { [weak self, weak pane] text, working in
            if let self, pane === self.toolbarPane { self.onStatusChange?(text, working) }
        }
        pane.onClosePane = { [weak self, weak pane] in if let pane { self?.closeFromUser(pane) } }
        pane.onShowArtboard = { [weak self, weak pane] folder, artboard in
            self?.showArtboard(folder, artboard, from: pane?.shownSession)
        }
        pane.onToggleSidebar = { [weak self] in self?.onToggleSidebar?() }
        pane.onToggleFiles = { [weak self] in self?.onToggleFiles?() }
        pane.onToggleApps = { [weak self] id in self?.toggleApps(of: id) }
        pane.onAppMoved = { [weak self, weak pane] old in
            if let self, let pane { self.canvasMoved(pane, from: old) }
        }
        pane.layoutItems = { [weak self, weak pane] in
            guard let self, let pane else { return [] }
            if let owner = pane.boardOwner { return self.layoutMenuItems(ofSession: owner, app: pane) }
            return pane.shownSession.map { self.layoutMenuItems(ofSession: $0) } ?? []
        }
        pane.onAppDrag = { [weak self, weak pane] drag in
            guard let self, let pane else { return }
            switch drag {
            case .began: self.deskDragBegan()
            case .moved(let point): if !self.isOnDesk(point) { self.deskDragLeft(with: pane) }
            case .ended(let point, let landed):
                self.deskDragEnded()
                // (With the button still down, Esc ended it.)
                if !landed, !self.isOnDesk(point), NSEvent.pressedMouseButtons & 1 == 0 { self.closeFromUser(pane) }
            }
        }
        pane.newSessionMenu = { [weak self] in self?.newSessionMenu?() }
        pane.onSplit = { [weak self, weak pane] edge in
            if let self, let pane { self.split(pane, edge: edge, showing: nil) }
        }
        // Files is the window's sidebar: the pane's session is selected (it
        // has focus from the click), so the sidebar shows its folder.
        pane.onShowFiles = { [weak self, weak pane] changesOnly in
            guard let self, let pane else { return }
            self.focus(pane)
            self.onShowFiles?(changesOnly)
        }
        pane.onOpenFileInFiles = { [weak self, weak pane] url, line in
            guard let self, let pane else { return }
            // A board's file (the agent says where it put the board): the board,
            // beside the chat.
            if let board = CanvasBoard.folder(containing: url, root: self.controller.rootURL) {
                return self.showArtboard(board, nil, from: pane.shownSession)
            }
            if url.hasDirectoryPath || (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                return NSWorkspace.shared.activateFileViewerSelecting([url])
            }
            self.focus(pane)
            self.onOpenFile?(url, line)
        }
        addChild(pane)
        return pane
    }

    /// Focus `pane`: the sidebar and the window's title follow it.
    func focus(_ pane: TerminalStackController) {
        defer { updateDesk() }
        focused = pane
        for p in panes { p.isFocused = p === pane }
        // A canvas is its chat's: the sidebar stays on the chat (its rows are there).
        // (One just deleted, whose panes are still closing, is nobody's.)
        if let id = (pane.shownSession ?? pane.boardOwner).flatMap({ controller.session(id: $0)?.id }) {
            if controller.selection != .session(id) { controller.selection = .session(id) }
        } else if controller.selection != nil {
            controller.selection = nil
        }
        pane.reemitChrome()
    }

    /// The keys back to the focused pane (something beside the desk, Folder
    /// Settings, is closing with them).
    func focusActivePane() {
        guard let focused else { return }
        giveKeyboard(to: focused)
    }

    /// The chat Edit ▸ Find looks in: the focused pane's, or the one the
    /// focused canvas or browser is beside. Nil while it isn't showing (its
    /// terminal is) or has nothing in it yet.
    var chatToSearch: ChatSessionView? {
        guard let focused, let id = focused.shownSession ?? focused.boardOwner, let chat = surfaces.chats[id],
              chat.isDescendant(of: view), !chat.isHiddenOrHasHiddenAncestor, !chat.session.items.isEmpty else { return nil }
        return chat
    }

    /// Focus `pane` from the keyboard (Next/Previous Pane): the keys go with
    /// the ring.
    private func focusWithKeyboard(_ pane: TerminalStackController) {
        focus(pane)
        giveKeyboard(to: pane)
    }

    /// Where the keys are before the panes change (`keyHolder`). Taking a
    /// view out of the window takes the keys from it (the window becomes
    /// first responder), so `rebuild` and `close` note them first and hand
    /// them back after (`restoreKeys`, `giveKeyboard`).
    private func keysInPanes() -> NSResponder? {
        guard let window = view.window else { return nil }
        return Self.keyHolder(window.firstResponder, in: window, panes: view)
    }

    /// After the panes changed: keys that were in them (`keysInPanes`) go
    /// back to the view that had them while it's still showing, else to what
    /// the focused pane shows.
    private func restoreKeys(_ keys: NSResponder?) {
        guard keys != nil, let window = view.window else { return }
        if let held = Self.returningKeyView(keys, in: window, panes: view) {
            if window.firstResponder !== held { window.makeFirstResponder(held) }
        } else if let focused {
            giveKeyboard(to: focused)
        }
    }

    /// Where the keys are, for a change to the panes in `container` to hand
    /// on: `responder` (the window's first responder) when it's in them, or
    /// the window itself (keys going nowhere); nil while they're elsewhere
    /// (the sidebar, a field in the toolbar), which a change to the panes
    /// leaves alone. A text field being edited holds the window's field
    /// editor, which leaves it once the field is out of the window: the
    /// field is what comes back.
    static func keyHolder(_ responder: NSResponder?, in window: NSWindow, panes container: NSView) -> NSResponder? {
        guard let responder else { return nil }
        if responder === window { return window }
        guard let held = responder as? NSView, held.isDescendant(of: container) else { return nil }
        if let editor = held as? NSTextView, editor.isFieldEditor,
           let field = editor.delegate as? NSView, field.isDescendant(of: container) {
            return field
        }
        return held
    }

    /// The view the keys go back to after a change to the panes in
    /// `container`: `keys` (from `keyHolder`) while it's still showing in
    /// them; nil once it's gone, or when they went nowhere — the focused pane
    /// takes them then.
    static func returningKeyView(_ keys: NSResponder?, in window: NSWindow, panes container: NSView) -> NSView? {
        guard let held = keys as? NSView, held.window === window, held.isDescendant(of: container),
              !held.isHiddenOrHasHiddenAncestor else { return nil }
        return held
    }

    /// The keys to what `pane` shows: its chat (the composer, or the agent's
    /// question), or its terminal. A pane with nothing to type into yet — empty, or its session still
    /// starting, which takes them once it's up — takes them from the pane left.
    private func giveKeyboard(to pane: TerminalStackController) {
        guard let window = view.window else { return }
        func isShown(_ v: NSView) -> Bool { v.isDescendant(of: pane.view) && !v.isHiddenOrHasHiddenAncestor }
        if let id = pane.shownSession, let chat = surfaces.chats[id], isShown(chat) {
            chat.focusComposer()
        } else if let id = pane.shownSession, let terminal = surfaces.terminals[id]?.view, isShown(terminal) {
            window.makeFirstResponder(terminal)
        } else if let responder = window.firstResponder as? NSView,
                  panes.contains(where: { $0 !== pane && responder.isDescendant(of: $0.view) }) {
            window.makeFirstResponder(nil)
        }
    }

    /// Sidebar selection → the focused pane, unless another pane already shows
    /// it. From a canvas, the pane of the chat it's beside: the canvases are
    /// swapped for the new chat's (`syncCanvases`).
    private func selectionChanged(_ selection: SidebarSelection?) {
        guard focused != nil else { return }
        guard case .session(let id)? = selection else {
            return   // deselecting keeps panes' content
        }
        if focused.boardOwner == id { return }   // one of its canvases has the focus
        remember()
        if let other = panes.first(where: { $0.shownSession == id }) {
            if other !== focused { focus(other) }
            return
        }
        if let owner = focused.boardOwner, let chat = panes.first(where: { $0.shownSession == owner }) {
            focused = chat
            for p in panes { p.isFocused = p === chat }
        }
        focused.show(id)
        focused.reemitChrome()
        syncCanvases()
        updateDesk()
        scheduleSave()
    }

    /// A board's notes to the chat it's beside (else the one that drew it),
    /// queued behind any running turn, shown or not (one not started yet takes
    /// them when it does); else to a chat showing here.
    func sendNotes(_ text: String, attachments: [ChatAttachment], board: URL) -> Bool {
        let beside = (focused.map { [$0] } ?? []) + panes
        guard let id = beside.first(where: { $0.shownBoard?.standardizedFileURL == board.standardizedFileURL && $0.boardOwner != nil })?
            .boardOwner ?? controller.designSession(forBoard: board) else {
            return chatPane(forBoard: board)?.sendToChat(text, attachments: attachments) ?? false
        }
        if let chat = surfaces.chats[id] {
            chat.applyDraft(text: text, urls: [], attachments: attachments, send: true)
        } else {
            surfaces.drafts[id, default: ChatDraft()].message.add(text: text, attachments: attachments)
            controller.selection = .session(id)
        }
        return true
    }

    /// The pane whose chat a board's notes go to: the board's own chat, else
    /// the focused chat, else any chat showing.
    func chatPane(forBoard folder: URL) -> TerminalStackController? {
        let chats = panes.filter(\.showsChat), owner = controller.designSession(forBoard: folder)
        return chats.first { owner != nil && $0.shownSession == owner } ?? chats.first { $0 === focused } ?? chats.first
    }

    // MARK: Splitting

    enum Edge {
        case leading, trailing, top, bottom
        var axis: Axis { self == .leading || self == .trailing ? .horizontal : .vertical }
        var isBefore: Bool { self == .leading || self == .top }
    }

    /// Split the focused pane (Split Right / Split Down); the new pane is
    /// empty and focused — pick a session in the sidebar to fill it.
    func splitFocused(_ edge: Edge, showing session: UUID? = nil) {
        split(focused, edge: edge, showing: session)
    }

    /// `sharing`: only `pane` makes room for it, with half of its own.
    func split(_ pane: TerminalStackController, edge: Edge, showing session: UUID?, sharing: Bool = false) {
        guard node(for: pane) != nil else { return }
        let newPane = makePane()
        insert(newPane, beside: pane, edge, sharing: sharing)
        let keys = rebuild(restoringKeys: false)
        if let session {
            panes.filter { $0 !== newPane && $0.shownSession == session }.forEach { $0.show(nil) }
            newPane.show(session)
        } else {
            newPane.show(nil)
        }
        focus(newPane)
        syncCanvases()
        // Keys that were in the panes go with the ring: to the session it
        // shows (an empty pane has nothing to take them yet).
        if keys != nil { giveKeyboard(to: newPane) }
        scheduleSave()
    }

    /// Into the tree on `edge` of `pane`: with half of its room (`sharing`),
    /// else the row or column it joins is shared out evenly.
    private func insert(_ new: TerminalStackController, beside pane: TerminalStackController, _ edge: Edge, sharing: Bool) {
        guard let leaf = node(for: pane) else { return }
        let newLeaf = Node(.leaf(new))
        if let parent = leaf.parent, case .split(let axis, var kids) = parent.kind, axis == edge.axis,
           let i = kids.firstIndex(where: { $0 === leaf }) {
            var shares = parent.fractions.count == kids.count ? parent.fractions : Array(repeating: 1 / CGFloat(kids.count), count: kids.count)
            shares[i] /= 2
            shares.insert(shares[i], at: i)
            kids.insert(newLeaf, at: edge.isBefore ? i : i + 1)
            parent.kind = .split(axis, kids)
            newLeaf.parent = parent
            parent.fractions = sharing ? shares : []   // (none: equal)
        } else {
            let replacement = Node(.leaf(pane))
            leaf.kind = .split(edge.axis, edge.isBefore ? [newLeaf, replacement] : [replacement, newLeaf])   // (in place: keeps its parent link)
            for c in leaf.children { c.parent = leaf }
            leaf.fractions = []
        }
    }

    /// Close a pane (its session keeps running and can be shown again).
    func close(_ pane: TerminalStackController) {
        guard panes.count > 1, let leaf = node(for: pane), let parent = leaf.parent else { return }
        let keys = keysInPanes()   // (before the pane's view, which may hold them, goes)
        pane.paneClosed()
        // A canvas's width goes to what it was beside: the chat and the other
        // canvases keep theirs. Any other pane's is shared out again.
        let sharesOut = pane.boardOwner == nil && parent.children.count > 2
        takeOut(leaf)
        if sharesOut { parent.fractions = [] }
        pane.view.removeFromSuperview()
        pane.removeFromParent()
        rebuild(restoringKeys: false)
        if focused === pane, let next = panes.first {
            // The ring moves on, and keys that were in the panes go with it.
            focus(next)
            if keys != nil { giveKeyboard(to: next) }
        } else {
            restoreKeys(keys)
        }
        scheduleSave()
    }

    func closeFocused() { if let focused { closeFromUser(focused) } }

    /// Move focus (and the keys) to the next/previous pane in reading order.
    func focusAdjacent(_ delta: Int) {
        let all = panes
        guard all.count > 1, let i = all.firstIndex(where: { $0 === focused }) else { return }
        focusWithKeyboard(all[(i + delta + all.count) % all.count])
    }

    /// Give every split's children equal sizes.
    func equalize() {
        func reset(_ n: Node) { n.fractions = []; n.children.forEach(reset) }
        reset(root)
        rebuild()
        scheduleSave()
    }

    // MARK: View hierarchy

    /// Rebuild the split views from the tree (pane views are reparented).
    /// The tree leaves the window and comes back, which would drop the keys:
    /// keys that were in the panes go back to the view that had them (else to
    /// the focused pane's content) unless `restoringKeys` is false, when the
    /// caller hands them on itself. Returns where they were (`keysInPanes`).
    @discardableResult
    private func rebuild(restoringKeys: Bool = true) -> NSResponder? {
        if holdsRebuilds {
            // The tree's links only: the views follow once, after the last change.
            rebuildHeld = true
            applyingFractions = true
            link(root)
            return nil
        }
        let keys = keysInPanes()
        // Building splits fires divider-tagged resizes from AppKit's own layout;
        // ignore them until our positions are applied.
        applyingFractions = true
        view.subviews.filter { $0 !== dropOverlay && $0 !== deskView }.forEach { $0.removeFromSuperview() }
        let top = build(root)
        top.translatesAutoresizingMaskIntoConstraints = false
        if dropOverlay.superview !== view { view.addSubview(dropOverlay) }
        view.addSubview(top, positioned: .below, relativeTo: dropOverlay)
        // The cards: in from the desk's edges. (A split's dividers are the desk between them.)
        let cardsTop = top.topAnchor.constraint(equalTo: view.topAnchor, constant: cardsTopInset)
        self.cardsTop = cardsTop
        let cardsTrailing = top.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -cardsTrailingInset)
        self.cardsTrailing = cardsTrailing
        NSLayoutConstraint.activate([
            cardsTop,
            top.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -DeskView.gap),
            top.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: DeskView.gap),
            cardsTrailing,
        ])
        let many = panes.count > 1
        for p in panes {
            p.hasNeighbors = many
            p.isFocused = p === focused
        }
        updateWindowCorners()
        if restoringKeys { restoreKeys(keys) }
        // Divider positions need the splits' real sizes: apply them after
        // this layout pass (positions computed from zero would clamp to the minimum).
        view.layoutSubtreeIfNeeded()
        // On screen already: at once, so the cards never show at AppKit's own sizes.
        if view.window != nil { applyFractions(root) }
        Task { [weak self] in
            guard let self else { return }
            self.view.layoutSubtreeIfNeeded()
            self.applyFractions(self.root)
            self.applyingFractions = false
            self.panes.forEach { $0.redrawSurface() }
            self.updateDesk()
        }
        return keys
    }

    /// Several changes in a row: the views are built once, after the last, and
    /// the keys stay where they were.
    private func once(_ changes: () -> Void) {
        guard !holdsRebuilds else { return changes() }
        let keys = keysInPanes()   // (before any pane goes)
        holdsRebuilds = true
        changes()
        holdsRebuilds = false
        guard rebuildHeld else { return }
        rebuildHeld = false
        rebuild(restoringKeys: false)
        restoreKeys(keys)
    }
    private var holdsRebuilds = false
    private var rebuildHeld = false
    private func link(_ node: Node) {
        for kid in node.children { kid.parent = node; link(kid) }
    }

    /// The panes at the window's top corners: the top-left one's strip makes
    /// room for the traffic lights (sidebar hidden), the top-right one's has
    /// the Files toggle.
    private func updateWindowCorners() {
        guard let root else { return }
        cardsTop?.constant = cardsTopInset
        cardsTrailing?.constant = -cardsTrailingInset
        func corner(_ node: Node, trailing: Bool) -> TerminalStackController? {
            switch node.kind {
            case .leaf(let pane): return pane
            case .split(let axis, let kids):
                // Side by side: the first or last; stacked: the top one either way.
                let kid = axis == .horizontal && trailing ? kids.last : kids.first
                return kid.flatMap { corner($0, trailing: trailing) }
            }
        }
        let leading = corner(root, trailing: false), trailing = corner(root, trailing: true)
        for p in panes {
            p.setWindowCorners(leading: p === leading && sidebarHidden && !isUnderTabRow, besideRail: railShown || tabBarShown, trailing: p === trailing && sidebarHidden, filesShown: filesShown)
        }
    }

    /// The top card's distance from the window's top. With nothing beside the
    /// desk (no sidebar, no rail) the traffic lights are on that card: its
    /// title bar comes up to them.
    private var cardsTopInset: CGFloat { sidebarHidden && !railShown && !tabBarShown ? 3 : DeskView.gap }
    private var cardsTop: NSLayoutConstraint?
    /// Beside Files, the split's 1 pt divider is part of the gap.
    private var cardsTrailingInset: CGFloat { filesShown && deskHost != nil ? DeskView.gap - 1 : DeskView.gap }
    private var cardsTrailing: NSLayoutConstraint?

    /// Set while we position dividers ourselves (don't record those as user moves).
    private var applyingFractions = false

    private func build(_ node: Node) -> NSView {
        switch node.kind {
        case .leaf(let pane):
            pane.view.removeFromSuperview()
            return pane.view
        case .split(let axis, let kids):
            let split = PaneSplitView()
            split.isVertical = axis == .horizontal
            split.dividerStyle = .thin
            split.delegate = self
            split.node = node
            for kid in kids {
                kid.parent = node
                split.addArrangedSubview(build(kid))
            }
            return split
        }
    }

    /// Apply saved fractions (or equal shares) to every split, top-down.
    private func applyFractions(_ node: Node) {
        guard case .split(_, let kids) = node.kind, let split = splitView(for: node) else { return }
        let total = split.isVertical ? split.bounds.width : split.bounds.height
        guard total > 0 else { return }
        let dividers = CGFloat(kids.count - 1) * split.dividerThickness
        let available = max(total - dividers, 0)
        let shares = node.fractions.count == kids.count ? node.fractions
            : Array(repeating: 1 / CGFloat(kids.count), count: kids.count)
        var position: CGFloat = 0
        for i in 0..<(kids.count - 1) {
            position = (position + available * shares[i]).rounded()   // (whole points: crisp edges, even gaps)
            split.setPosition(position, ofDividerAt: i)
            position += split.dividerThickness
        }
        kids.forEach(applyFractions)
    }

    private func splitView(for node: Node) -> PaneSplitView? {
        func find(_ v: NSView) -> PaneSplitView? {
            if let s = v as? PaneSplitView, s.node === node { return s }
            // (Only through the splits: a pane's own views hold none.)
            guard v === view || v is PaneSplitView else { return nil }
            for sub in v.subviews { if let s = find(sub) { return s } }
            return nil
        }
        return find(view)
    }

    private func leaves(_ node: Node?) -> [Node] {
        guard let node else { return [] }
        if case .leaf = node.kind { return [node] }
        return node.children.flatMap(leaves)
    }

    private func node(for pane: TerminalStackController) -> Node? { leaves(root).first { $0.pane === pane } }

    // MARK: NSSplitViewDelegate

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposed: CGFloat, ofSubviewAt index: Int) -> CGFloat {
        let minimum: CGFloat = splitView.isVertical ? 280 : 160
        let start = splitView.isVertical ? splitView.arrangedSubviews[index].frame.minX : splitView.arrangedSubviews[index].frame.minY
        return max(proposed, start + minimum)
    }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposed: CGFloat, ofSubviewAt index: Int) -> CGFloat {
        let minimum: CGFloat = splitView.isVertical ? 280 : 160
        let next = splitView.arrangedSubviews[index + 1].frame
        let end = splitView.isVertical ? next.maxX : next.maxY
        return min(proposed, end - minimum - splitView.dividerThickness)
    }

    /// Grabbed anywhere in the gap, and a little into the cards beside it.
    func splitView(_ splitView: NSSplitView, effectiveRect proposed: NSRect, forDrawnRect drawn: NSRect,
                   ofDividerAt index: Int) -> NSRect {
        drawn.insetBy(dx: splitView.isVertical ? -DeskView.grabMargin : 0, dy: splitView.isVertical ? 0 : -DeskView.grabMargin)
    }

    /// Remember divider positions as fractions (survive window resizes, relaunch).
    func splitViewDidResizeSubviews(_ notification: Notification) {
        placeCards()   // their soft edges move with them
        updateDeskSoon()
        // Only real divider drags (AppKit tags them with the divider index) —
        // not the resizes from building splits or our own positioning.
        guard !applyingFractions, notification.userInfo?["NSSplitViewDividerIndex"] != nil,
              let split = notification.object as? PaneSplitView, let node = split.node,
              split.window?.inLiveResize == false else { return }
        let sizes = split.arrangedSubviews.map { split.isVertical ? $0.frame.width : $0.frame.height }
        let total = sizes.reduce(0, +)
        guard total > 0 else { return }
        node.fractions = sizes.map { $0 / total }
        scheduleSave()
    }

    // MARK: Drag to a place on the desk

    private let dropOverlay = DeskDropOverlay()

    /// A drag of ours began: from now until it ends the desk's places are over
    /// everything on it (a page in a browser would take the drag itself).
    func deskDragBegan() {
        guard isViewLoaded else { return }
        dropOverlay.frame = view.bounds
        dropOverlay.autoresizingMask = [.width, .height]
        view.addSubview(dropOverlay)
        dropOverlay.shown = nil
        dropOverlay.isHidden = false
        draggingOurs = true
    }
    private var draggingOurs = false

    func deskDragEnded() {
        draggingOurs = false
        dropOverlay.shown = nil
        dropOverlay.isHidden = true
    }

    /// An app dragged by its title bar is over nothing here: say what letting go does.
    func deskDragLeft(with pane: TerminalStackController) {
        dropOverlay.shown = .init(card: dropOverlay.convert(pane.view.bounds, from: pane.view), zones: [.all: "Let Go to Take It Off the Desk"], lit: .all)
    }

    /// Whether a point on the screen is on the desk (its cards, and the gaps between).
    func isOnDesk(_ point: NSPoint) -> Bool {
        guard let window = view.window else { return false }
        return view.bounds.contains(view.convert(window.convertPoint(fromScreen: point), from: nil))
    }

    /// The pane that shows it now (nil: it isn't on the desk).
    private func pane(showing item: DeskItem) -> TerminalStackController? {
        switch item {
        case .session(let id): panes.first { $0.shownSession == id }
        case .app(let ref, let id): pane(showing: ref, of: id)
        }
    }

    /// Where an item can go on `pane`, by name (none: it's that one).
    func zones(for item: DeskItem, on pane: TerminalStackController) -> [DeskZone: String] {
        let there = self.pane(showing: item)
        guard there !== pane else { return [:] }
        var zones: [DeskZone: String] = [.leading: "Left", .trailing: "Right", .top: "Above", .bottom: "Below"]
        if there != nil { zones[.middle] = "Swap" } else if pane.app == nil, pane.shownSession == nil { zones[.middle] = "Here" } else {
            // An app is beside its chat, never in the place of one.
            if case .app = item, pane.app == nil {} else { zones[.middle] = "Replace" }
        }
        return zones
    }

    /// Whether the chat an app is beside is on the desk (else it comes with it).
    private func isChatUp(_ item: DeskItem) -> Bool {
        if case .app(_, let id) = item { panes.contains { $0.shownSession == id } } else { true }
    }

    private func dropTarget(_ item: DeskItem, at point: NSPoint) -> (shown: DeskDropOverlay.Shown, pane: TerminalStackController?)? {
        // Only this window's folder's (another window's would open empty here).
        guard controller.session(id: item.chat) != nil else { return nil }
        dropOverlay.frame = view.bounds
        guard isChatUp(item) else {
            return (.init(card: dropOverlay.bounds.insetBy(dx: DeskView.gap, dy: DeskView.gap), zones: [.all: "Open with Its Chat"], lit: .all), nil)
        }
        guard let pane = panes.first(where: { $0.view.convert($0.view.bounds, to: view).contains(point) }) else { return nil }
        let zones = zones(for: item, on: pane)
        guard !zones.isEmpty else { return nil }
        let card = dropOverlay.convert(pane.view.bounds, from: pane.view), at = dropOverlay.convert(point, from: view)
        let lit = DeskZone.at(CGPoint(x: (at.x - card.minX) / max(card.width, 1), y: (at.y - card.minY) / max(card.height, 1)),
                              hasMiddle: zones[.middle] != nil)
        return (.init(card: card, zones: zones, lit: lit), pane)
    }

    private func dragUpdated(_ info: NSDraggingInfo) -> NSDragOperation {
        guard let item = DeskItem(info.draggingPasteboard),
              let target = dropTarget(item, at: view.convert(info.draggingLocation, from: nil)) else {
            dropOverlay.shown = nil
            return []
        }
        if dropOverlay.superview !== view { view.addSubview(dropOverlay) }
        dropOverlay.isHidden = false
        dropOverlay.shown = target.shown
        return .move
    }

    private func performDrop(_ info: NSDraggingInfo) -> Bool {
        defer { deskDragEnded() }
        guard let item = DeskItem(info.draggingPasteboard),
              let target = dropTarget(item, at: view.convert(info.draggingLocation, from: nil)) else { return false }
        place(item, on: target.pane, target.shown.lit)
        return true
    }

    /// Put a session or an app somewhere on the desk: beside `pane`, or in its
    /// place. `pane` nil: with its chat, which isn't up.
    func place(_ item: DeskItem, on pane: TerminalStackController?, _ zone: DeskZone) {
        guard let pane else {
            if case .app(let ref, let id) = item { showCanvas(ref, of: id, alone: false) }
            return
        }
        // By hand: no layout holds from here on.
        arrangement = nil
        largeApp = nil
        once {
            let there = self.pane(showing: item)
            if case .app(let ref, let id) = item, there == nil {
                controller.openCanvas(ref, in: id, alone: false)
                guard self.pane(showing: item) != nil else { return }   // (gone meanwhile)
            }
            if let edge = zone.edge {
                if let shown = there ?? self.pane(showing: item) { move(shown, beside: pane, edge) } else {
                    split(pane, edge: edge, showing: item.chat, sharing: true)
                }
            } else if let there {
                swap(there, pane)
            } else {
                let old = pane.app
                if case .session(let id) = item { pane.show(id) } else if let new = self.pane(showing: item) {
                    swap(new, pane)
                    if old == nil || old?.owner == nil { close(pane) }   // (an empty pane, or a canvas no chat has)
                }
                if let old, let owner = old.owner { controller.closeCanvas(old.ref, in: owner) }
            }
            if let shown = self.pane(showing: item) { focus(shown) }
            syncCanvases()
        }
        updateDesk()
        scheduleSave()
    }

    /// A card goes from where it is to an edge of another.
    private func move(_ pane: TerminalStackController, beside target: TerminalStackController, _ edge: Edge) {
        guard pane !== target, let leaf = node(for: pane) else { return }
        takeOut(leaf)
        insert(pane, beside: target, edge, sharing: true)
        rebuild()
    }

    // MARK: What's on the desk (View ▸ Arrange)

    /// The chat you're in, or whose app you're in.
    var currentChat: UUID? { (focused?.shownSession ?? focused?.boardOwner).flatMap { controller.session(id: $0)?.id } }

    /// Its apps, on the desk or not, as the sidebar lists them.
    func apps(listedFor id: UUID) -> [CanvasRef] {
        guard let session = controller.session(id: id) else { return [] }
        return controller.canvasList(of: session).map(\.ref) + (controller.browsers[id] ?? []).map(\.ref)
    }

    /// The chat you're in, then its apps: what each is called, and whether it's up.
    var places: [(name: String, symbol: String, isUp: Bool)] {
        guard let id = currentChat else { return [] }
        return [("Chat", "bubble.left", panes.contains { $0.shownSession == id })] + apps(listedFor: id).map { ref in
            let app = DeskApp.make(ref, of: id, in: controller)
            return (controller.appName(ref, of: id) ?? app?.kind ?? "App", app?.symbol ?? "macwindow", pane(showing: ref, of: id) != nil)
        }
    }

    /// ⌘1 the chat, ⌘2… its apps in order: the chat takes the focus; an app
    /// comes to the desk with it, or leaves.
    func toggle(place n: Int) {
        guard let id = currentChat else { return }
        guard n > 0 else { return focusChatWithKeyboard(id) }
        let apps = apps(listedFor: id)
        guard apps.indices.contains(n - 1) else { return }
        let app = apps[n - 1]
        if let pane = pane(showing: app, of: id) { return closeFromUser(pane) }
        showCanvas(app, of: id, alone: false)
        focusApp(app, of: id)
    }

    private func focusChatWithKeyboard(_ id: UUID) {
        if let pane = panes.first(where: { $0.shownSession == id }) { focusWithKeyboard(pane) }
    }

    /// The current chat has nothing beside it here.
    var isJustTheChat: Bool { currentChat.map { controller.shownCanvases(of: $0).isEmpty } ?? true }

    // MARK: Persistence

    typealias Saved = SavedPaneLayout

    private func scheduleSave() {
        guard saveTask == nil else { return }
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self, !self.layoutForgotten else { return }
            self.saveTask = nil
            var saved = self.saved(self.root)
            saved.arrangement = self.arrangement
            if let data = try? JSONEncoder().encode(saved) {
                UserDefaults.standard.set(data, forKey: self.layoutKey)
            }
        }
    }

    private func saved(_ n: Node) -> Saved {
        switch n.kind {
        case .leaf(let p): Saved(session: p.shownSession, board: p.shownBoard.map(relativeBoardPath),
                                 page: p.shownPage, owner: p.boardOwner, browser: p.shownBrowser)
        case .split(let a, let kids): Saved(axis: a, children: kids.map(saved), fractions: n.fractions)
        }
    }

    /// The window closed while the app runs (not at quit, whose layout is
    /// restored at launch): drop its saved layout, so the next window to take
    /// its index doesn't open on the sessions this one showed.
    func forgetLayout() {
        layoutForgotten = true
        UserDefaults.standard.removeObject(forKey: layoutKey)
    }

    private func restoreLayout() -> Node? {
        // An earlier build's Files panes are gone (Files is the sidebar now).
        guard let data = UserDefaults.standard.data(forKey: layoutKey),
              let read = try? JSONDecoder().decode(Saved.self, from: data), let saved = read.withoutFiles() else { return nil }
        arrangement = read.arrangement
        var seen: Set<UUID> = []
        @MainActor func decode(_ s: Saved) -> Node? {
            if let axis = s.axis, let kids = s.children?.compactMap(decode), !kids.isEmpty {
                if kids.count == 1 { return kids[0] }
                let n = Node(.split(axis, kids))
                kids.forEach { $0.parent = n }
                if let fractions = s.fractions, fractions.count == kids.count { n.fractions = fractions }
                return n
            }
            let pane = makePane()
            // Restore only sessions that still exist, each in one pane.
            if let id = s.session, controller.session(id: id) != nil, seen.insert(id).inserted {
                pane.show(id)
            } else if let browser = s.browser {
                // (Closed meanwhile, or put away: the pane goes, `syncCanvases`.)
                if let owner = s.owner, saved.shows(owner) { pane.show(BrowserApp(browser, owner: owner, controller: controller)) }
            } else if let board = s.board {
                let folder = controller.rootURL.appending(path: board, directoryHint: .isDirectory)
                if FileManager.default.fileExists(atPath: folder.appending(path: CanvasBoard.fileName).path(percentEncoded: false)) {
                    // (A layout from before canvases had owners: the board's own chat, if it's here too.)
                    let owner = s.owner ?? controller.designSession(forBoard: folder)
                    pane.show(CanvasApp(folder, page: s.page, owner: owner.flatMap { saved.shows($0) ? $0 : nil }, controller: controller))
                }
            }
            return Node(.leaf(pane))
        }
        return decode(saved)
    }

    // MARK: Canvas

    /// A board's folder as saved: relative to the workspace root.
    private func relativeBoardPath(_ folder: URL) -> String {
        let root = controller.rootURL.standardizedFileURL.path(percentEncoded: false)
        var path = folder.standardizedFileURL.path(percentEncoded: false)
        if path.count > 1, path.hasSuffix("/") { path.removeLast() }
        let base = root.hasSuffix("/") ? root : root + "/"
        return path.hasPrefix(base) ? String(path.dropFirst(base.count)) : path
    }

    /// The panes follow each chat on screen's open canvases: one that closed,
    /// or whose chat isn't showing any more, goes; one that isn't up yet opens
    /// beside its chat, in a pane a canvas just left if there is one (another
    /// chat's canvases take the last chat's places, so nothing moves), else
    /// where `place` puts it. A canvas opened on its own, with no chat, stays.
    private func syncCanvases() {
        guard isViewLoaded, root != nil else { return }
        guard !syncingCanvases else { return syncAgain = true }
        syncingCanvases = true
        once {
            followCanvases()
            syncingCanvases = false
        }
        updateDeskSoon()
    }

    private func followCanvases() {
        remember()
        var changed: Set<UUID> = [], came: Set<UUID> = []
        repeat {
            syncAgain = false
            let chats = panes.compactMap(\.shownSession)
            var spare = panes.filter { $0.boardOwner != nil }
            var missing: [(chat: UUID, canvas: CanvasRef)] = []
            for id in chats {
                for canvas in controller.shownCanvases(of: id) {
                    if let i = spare.firstIndex(where: { $0.boardOwner == id && $0.app?.ref.matches(canvas) == true }) {
                        spare.remove(at: i)
                    } else {
                        missing.append((id, canvas))
                    }
                }
            }
            for (id, canvas) in missing {
                guard let app = DeskApp.make(canvas, of: id, in: controller) else { continue }
                // Its own pane left over, or one of a chat no longer showing: never another shown chat's.
                let free = spare.firstIndex { $0.boardOwner == id } ?? spare.firstIndex { pane in !chats.contains { $0 == pane.boardOwner } }
                if let free {
                    spare.remove(at: free).show(app)
                    came.insert(id)
                } else if let chat = panes.first(where: { $0.shownSession == id }) {
                    place(app, besideChat: chat)
                    changed.insert(id)
                }
                scheduleSave()
            }
            for pane in spare {
                let owner = pane.boardOwner
                let next = panes.first { $0.shownSession == owner }   // the ring goes to its chat
                if pane === focused, let next { focus(next) }
                if let shown = owner.flatMap({ chats.contains($0) ? $0 : nil }) ?? chats.first { changed.insert(shown) }
                if panes.count > 1 { close(pane) } else { pane.show(owner.flatMap { controller.session(id: $0) == nil ? nil : $0 }) }
            }
        } while syncAgain
        // In the arrangement that was picked, whatever came or went.
        if arrangement != nil {
            for chat in panes where chat.shownSession.map(changed.contains) == true { arrange(chat) }
        } else {
            for id in came.union(changed) { putBack(id) }
        }
    }

    /// Where each chat's cards were when it was last here with these apps:
    /// going to another chat and back, or hiding an app and showing it again,
    /// has them where you put them.
    private var lastPlaces: [UUID: [Set<String>: SavedPaneLayout]] = [:]

    /// The one chat on the desk, with nothing but its own apps (nil: more, or none up).
    private var onlyChat: UUID? {
        guard panes.count > 1, let id = panes.compactMap(\.shownSession).first,
              panes.allSatisfy({ $0.shownSession == id || $0.boardOwner == id }) else { return nil }
        return id
    }
    private func appKeys(of id: UUID) -> Set<String> {
        Set(panes.compactMap { $0.boardOwner == id ? $0.app.map { $0.ref.browser?.uuidString ?? $0.ref.board } : nil })
    }

    private func remember() {
        if let id = onlyChat { lastPlaces[id, default: [:]][appKeys(of: id)] = saved(root) }
    }

    private func putBack(_ id: UUID) {
        guard onlyChat == id, let layout = lastPlaces[id]?[appKeys(of: id)] else { return }
        var left = panes
        func made(_ s: SavedPaneLayout) -> Node? {
            if let axis = s.axis, let children = s.children {
                let kids = children.compactMap(made)
                guard kids.count == children.count else { return nil }
                let node = Node(.split(axis, kids))
                node.fractions = s.fractions ?? []
                return node
            }
            guard let i = left.firstIndex(where: {
                s.session != nil ? $0.shownSession == s.session : s.browser != nil ? $0.shownBrowser == s.browser
                    : $0.shownBoard.map(relativeBoardPath) == s.board
            }) else { return nil }
            return Node(.leaf(left.remove(at: i)))
        }
        guard let was = made(layout), left.isEmpty else { return }
        root.kind = was.kind
        root.fractions = was.fractions
        rebuild()   // (sets the parents)
    }

    private var syncingCanvases = false
    /// The open canvases changed while the panes were following them.
    private var syncAgain = false

    /// Where a chat's next app goes: the first beside the chat (which keeps
    /// about a third), the second under that, then along the bottom row.
    nonisolated enum AppSpot: Equatable { case besideChat, under, inRow }
    nonisolated static func spot(forApp count: Int) -> AppSpot { count == 0 ? .besideChat : count == 1 ? .under : .inRow }

    /// The shares of a chat and its apps, and of the first app and the ones under it.
    private static let chatShares: [CGFloat] = [0.36, 0.64]
    private static let stackShares: [CGFloat] = [0.55, 0.45]

    /// A pane for a chat's next app. The focus and the keys stay where they are.
    private func place(_ app: DeskApp, besideChat chat: TerminalStackController) {
        let apps = panes.filter { $0.boardOwner == chat.shownSession }
        guard let anchor = node(for: apps.last ?? chat) else { return }
        let added = makePane(), new = Node(.leaf(added))
        func split(_ leaf: Node, _ axis: Axis, _ shares: [CGFloat]) {
            guard let pane = leaf.pane else { return }
            leaf.kind = .split(axis, [Node(.leaf(pane)), new])   // (in place: keeps its parent link)
            for kid in leaf.children { kid.parent = leaf }
            leaf.fractions = shares
        }
        switch Self.spot(forApp: apps.count) {
        case .besideChat: split(anchor, .horizontal, Self.chatShares)
        case .under: split(anchor, .vertical, Self.stackShares)
        case .inRow:
            // The row the last one is in, unless that's the chat's own.
            if let row = anchor.parent, case .split(.horizontal, var kids) = row.kind, !kids.contains(where: { $0.pane === chat }),
               let i = kids.firstIndex(where: { $0 === anchor }) {
                kids.insert(new, at: i + 1)
                new.parent = row
                row.kind = .split(.horizontal, kids)
                row.fractions = []   // shared out again
            } else {
                split(anchor, .horizontal, [])
            }
        }
        added.show(app)
        rebuild()
    }

    // MARK: Layouts

    /// How a chat and its apps are arranged, once picked (nil: each new app
    /// goes where `spot` puts it). It holds as apps come and go.
    private(set) var arrangement: DeskArrangement?
    /// The app that's the large one, in a layout with one.
    private weak var largeApp: TerminalStackController?

    /// A chat's apps, in the order a layout places them: the large one first.
    private func apps(of id: UUID) -> [TerminalStackController] {
        var apps = panes.filter { $0.boardOwner == id }
        if arrangement?.layout == .focus, apps.count > 1 {
            // (A layout just restored: the large one is on the side away from the chat.)
            let large = apps.firstIndex { $0 === largeApp } ?? (arrangement?.chatTrailing == true ? 0 : apps.count - 1)
            apps.insert(apps.remove(at: large), at: 0)
        }
        return apps
    }

    /// Arrange a chat and its apps this way, from now on. `large`: the app to give the most room.
    func arrange(ofSession id: UUID, as new: DeskArrangement, large: TerminalStackController? = nil) {
        guard let chat = panes.first(where: { $0.shownSession == id }) else { return }
        var apps = apps(of: id)
        if let large, let i = apps.firstIndex(where: { $0 === large }) { apps.insert(apps.remove(at: i), at: 0) }
        arrangement = new
        arrange(chat, with: apps)
    }

    private func arrange(_ chat: TerminalStackController, with ordered: [TerminalStackController]? = nil) {
        guard let arrangement, let id = chat.shownSession else { return }
        let cards = [chat] + (ordered ?? apps(of: id))
        guard let shape = arrangement.shape(apps: cards.count - 1) else { return }
        largeApp = arrangement.layout == .focus ? cards[1] : nil
        // The apps come out of the tree; the chat's place becomes all of them.
        for app in cards.dropFirst() { node(for: app).map(takeOut) }
        guard let place = node(for: chat) else { return }
        func built(_ shape: DeskShape) -> Node {
            switch shape {
            case .card(let i): return Node(.leaf(cards[i]))
            case .split(let axis, let kids, let shares):
                let node = Node(.split(axis, kids.map(built)))
                node.fractions = shares
                return node
            }
        }
        let made = built(shape)
        place.kind = made.kind
        place.fractions = made.fractions
        rebuild()   // (sets the parents)
        scheduleSave()
    }

    /// Two cards trade places.
    private func swap(_ a: TerminalStackController, _ b: TerminalStackController) {
        guard let one = node(for: a), let two = node(for: b) else { return }
        (one.kind, two.kind) = (.leaf(b), .leaf(a))
        if largeApp === a { largeApp = b } else if largeApp === b { largeApp = a }
        rebuild()
        scheduleSave()
    }

    /// A leaf leaves the tree: its neighbor gets its share, and a split left
    /// with one child is that child.
    private func takeOut(_ leaf: Node) {
        guard let parent = leaf.parent, case .split(let axis, var kids) = parent.kind,
              let i = kids.firstIndex(where: { $0 === leaf }) else { return }
        var shares = parent.fractions.count == kids.count ? parent.fractions : Array(repeating: 1 / CGFloat(kids.count), count: kids.count)
        kids.remove(at: i)
        let share = shares.remove(at: i)
        if kids.count == 1 {
            parent.kind = kids[0].kind
            parent.fractions = kids[0].fractions
            for kid in parent.children { kid.parent = parent }
        } else {
            shares[max(i - 1, 0)] += share
            parent.kind = .split(axis, kids)
            parent.fractions = shares
        }
    }

    /// The layouts for a chat and its apps, from the map on an app's title bar
    /// or row (`app`: which one), or the chat's ⋯. Empty with no apps up.
    func layoutMenuItems(ofSession id: UUID, app: TerminalStackController? = nil) -> [NSMenuItem] {
        let apps = apps(of: id), layouts = DeskLayout.available(apps: apps.count)
        guard !layouts.isEmpty else { return [] }
        let now = arrangement ?? DeskArrangement(layout: .stack)
        // "Large" is this app's, or the one that has it.
        let large = app ?? apps[0]
        // Each one's map, with the card this is filled in (no app: the chat).
        let card = app.flatMap { app in apps.firstIndex { $0 === app } }.map { $0 + 1 } ?? 0
        func map(_ arrangement: DeskArrangement) -> NSImage? {
            let filled = arrangement.layout == .focus && app != nil ? 1 : card
            return arrangement.shape(apps: apps.count).map { DeskMap.image(of: $0.frames, filled: filled) }
        }
        var items = layouts.map { layout in
            let new = DeskArrangement(layout: layout, chatTrailing: now.chatTrailing)
            let item = NSMenuItem(layout.title(apps: apps.count, large: large.cardName)) { [weak self, weak large] in
                self?.arrange(ofSession: id, as: new, large: layout == .focus ? large : nil)
            }
            item.state = layout == now.layout && (layout != .focus || large === apps[0]) ? .on : .off
            return item.showingImage(map(new))
        }
        items.append(.separator())
        let side = NSMenuItem("Chat on the Right") { [weak self] in
            self?.arrange(ofSession: id, as: DeskArrangement(layout: now.layout, chatTrailing: !now.chatTrailing))
        }
        side.state = now.chatTrailing ? .on : .off
        if now.hasSides { items.append(side.showingImage(map(DeskArrangement(layout: now.layout, chatTrailing: true)))) }
        if let app {
            items += apps.filter { $0 !== app }.map { other in
                NSMenuItem("Swap with “\(other.cardName)”", symbol: "arrow.left.arrow.right") { [weak self, weak app, weak other] in
                    if let app, let other { self?.swap(app, other) }
                }.showingImage()
            }
        }
        if items.last?.isSeparatorItem == true { items.removeLast() }
        return items
    }

    /// The same, for an app's row in the sidebar.
    func layoutMenuItems(for canvas: CanvasRef, of id: UUID) -> [NSMenuItem] {
        layoutMenuItems(ofSession: id, app: pane(showing: canvas, of: id))
    }

    private func pane(showing canvas: CanvasRef, of id: UUID) -> TerminalStackController? {
        panes.first { $0.boardOwner == id && $0.app?.ref.matches(canvas) == true }
    }

    /// The app of a chat's that you're in (nil: the chat itself, or neither).
    func focusedApp(of id: UUID) -> CanvasRef? {
        focused?.boardOwner == id ? focused?.app?.ref : nil
    }

    /// Where a chat itself is on the desk (`position(of:in:)`).
    func position(ofChat id: UUID) -> CGRect? {
        panes.first { $0.shownSession == id }.flatMap { position(ofCard: $0.view) }
    }

    /// From one of a chat's apps to the chat.
    func focusChat(_ id: UUID) {
        if let pane = panes.first(where: { $0.shownSession == id }), pane !== focused { focus(pane) }
    }

    /// The files a chat's last turn changed.
    func filesChangedLastTurn(of id: UUID) -> Set<String> { surfaces.chats[id]?.session.filesChangedLastTurn ?? [] }

    /// A canvas went to another page itself (⌥⌘], a link in it, its page
    /// gone): its chat has that one open now.
    private func canvasMoved(_ pane: TerminalStackController, from old: CanvasRef) {
        if let id = pane.boardOwner, let now = pane.app?.ref, now != old {
            controller.replaceCanvas(old, with: now, in: id)
        }
        scheduleSave()
    }

    /// A chat's canvas, from its row under it: the only one beside it
    /// (`alone`), or with the ones open. The chat comes up if it isn't showing.
    func showCanvas(_ canvas: CanvasRef, of id: UUID, alone: Bool) {
        controller.openCanvas(canvas, in: id, alone: alone)
        if !panes.contains(where: { $0.shownSession == id }) { controller.selection = .session(id) }
    }

    /// An app's row or tile clicked: it comes up beside its chat, or takes the
    /// focus if it's there. `alone` (⌥): the others go.
    func pickApp(_ canvas: CanvasRef, of id: UUID, alone: Bool) {
        if !alone, focusApp(canvas, of: id) { return }
        showCanvas(canvas, of: id, alone: alone)
    }

    /// A chat's canvases, from its title strip or row: the ones it had open,
    /// made the first time.
    func openBoard(ofSession id: UUID) {
        // A chat that drew on a board of its own choosing (the canvas skill
        // names one) gets that board, not a new empty one.
        if let name = surfaces.chats[id]?.session.lastBoardName,
           let drawn = ChatWebTranscript.board(named: name, root: controller.rootURL) {
            adopt(drawn, for: id)
        }
        guard let session = controller.session(id: id) else { return }
        if controller.boardFolder(of: session) == nil {
            guard let made = controller.addBoard(to: id) else { return }
            tell(id, about: made)
        }
        // (One whose board is gone, or none: its latest canvas.)
        let canOpen = controller.session(id: id)?.openCanvases.contains { controller.boardFolder($0.board) != nil } ?? false
        if !canOpen, let board = controller.session(id: id)?.boards.last(where: { controller.boardFolder($0) != nil }) {
            // Beside a browser that's there; else on its own.
            controller.openCanvas(CanvasRef(board: board), in: id, alone: !controller.shownCanvases(of: id).contains { $0.browser != nil })
        }
        controller.setBoardHidden(id, false)
        if !panes.contains(where: { $0.shownSession == id }) { controller.selection = .session(id) }
    }

    /// New Canvas: a blank one beside the chat and its others — the one it
    /// closed with nothing on it yet, else a new one.
    func newCanvas(for id: UUID) {
        let closed = controller.blankBoard(of: id).flatMap { blank in
            controller.shownCanvases(of: id).contains { $0.board == controller.relativeBoard(blank) } ? nil : blank
        }
        guard let blank = closed ?? controller.addBoard(to: id, besidesBlank: true) else { return }
        tell(id, about: blank)
        pickApp(CanvasRef(board: controller.relativeBoard(blank)), of: id, alone: false)
    }

    /// A chat that's already running was told nothing at launch.
    private func tell(_ id: UUID, about board: URL) {
        guard let session = controller.session(id: id) else { return }
        let path = board.path(percentEncoded: false)
        surfaces.chats[id]?.session.noteBoard(
            controller.runsOnMac(session) ? path : controller.sandboxWorkdir(path, agent: session.containerAgentKind))
    }

    /// Make a board a chat drew on, or links to, one of its own: its canvases
    /// are rows under it, and show as a pair with it. Never another chat's.
    /// Not `telling`: the agent drew it itself, and nothing opens for it.
    private func adopt(_ board: URL, for id: UUID, telling: Bool = true) {
        guard let session = controller.session(id: id), !session.boards.contains(controller.relativeBoard(board)),
              controller.adoptBoard(board, for: id, quietly: !telling) else { return }
        if telling { tell(id, about: board) }
    }

    /// The boards a chat's turn drew on are its own. None opens by itself: its row appears.
    func adoptDrawnBoards(of id: UUID) {
        for name in surfaces.chats[id]?.session.drawnBoardNames ?? [] {
            if let board = ChatWebTranscript.board(named: name, root: controller.rootURL) { adopt(board, for: id, telling: false) }
        }
    }

    /// View ▸ Canvas ▸ Open Canvas: beside the chat you're in (a guest there until the
    /// chat draws on it); with no chat, on its own.
    func presentBoard(_ folder: URL) {
        if let id = focused.shownSession ?? focused.boardOwner { showBoard(folder, nil, in: id) } else { openBoard(folder) }
    }

    /// Show a board on its own: the pane already showing it, else the focused one.
    func openBoard(_ folder: URL) {
        if let holder = panes.first(where: { $0.shownBoard?.standardizedFileURL == folder.standardizedFileURL }) {
            return focus(holder)
        }
        focused.show(CanvasApp(folder, controller: controller))
        focused.reemitChrome()
        syncCanvases()
        updateDesk()
        scheduleSave()
    }

    // MARK: The desk

    /// The window's desk, behind its whole split (nil: one of these panes' own).
    weak var deskHost: DeskSplitView? {
        didSet {
            deskView.removeFromSuperview()
            updateWindowCorners()
            updateDesk()
        }
    }
    private let deskView = DeskView()
    private var ground: DeskGround { deskHost?.ground ?? deskView.ground }

    /// The cards where they are now: their soft edges follow at once as the
    /// window or a divider moves.
    func placeCards() {
        guard isViewLoaded, root != nil else { return }
        let desk: NSView = deskHost ?? deskView
        ground.show(panes.filter { $0.view.window != nil || deskHost == nil }.map {
            .init(id: ObjectIdentifier($0), frame: desk.convert($0.view.bounds, from: $0.view), inUse: $0.user != nil)
        })
    }
    /// The cards moved, or the desk's color changed: Files, on the same desk,
    /// and the sidebar's little maps follow.
    var onDeskChange: (() -> Void)?

    private func frame(of pane: TerminalStackController) -> NSRect { pane.view.convert(pane.view.bounds, to: view) }

    /// Where a chat's app is on the desk, as a share of it (0–1, from the
    /// top left); nil: it isn't up.
    func position(of canvas: CanvasRef, in id: UUID) -> CGRect? {
        pane(showing: canvas, of: id).flatMap { position(ofCard: $0.view) }
    }

    /// Where a card is on the desk, Files' part of it included.
    func position(ofCard card: NSView) -> CGRect? {
        guard isViewLoaded, root != nil, card.window === view.window else { return nil }
        var all = view.bounds
        if filesShown, let deskHost { all.size.width = deskHost.bounds.maxX - deskHost.convert(all, from: view).minX }
        guard all.width > 0, all.height > 0 else { return nil }
        let f = view.convert(card.bounds, from: card)
        return CGRect(x: f.minX / all.width, y: 1 - f.maxY / all.height, width: f.width / all.width, height: f.height / all.height)
    }

    /// Bring a chat's app that's on the desk into focus; false: it isn't up.
    @discardableResult
    func focusApp(_ canvas: CanvasRef, of id: UUID) -> Bool {
        guard let pane = pane(showing: canvas, of: id) else { return false }
        focus(pane)
        return true
    }

    private var deskUpdateQueued = false

    /// `updateDesk` once the layout pass under way is done (frames settled,
    /// and no view changes from inside it).
    private func updateDeskSoon() {
        guard !deskUpdateQueued else { return }
        deskUpdateQueued = true
        DispatchQueue.main.async { [weak self] in
            self?.deskUpdateQueued = false
            self?.updateDesk()
        }
    }

    /// Whether panes would be left if this chat's, and its canvases', closed.
    private func othersWouldStay(_ pane: TerminalStackController) -> Bool {
        guard let id = pane.shownSession else { return false }
        return panes.contains { $0 !== pane && $0.boardOwner != id }
    }

    /// The panes as cards: the desk under them, the light behind the one an
    /// agent is using, and each one's title bar.
    func updateDesk() {
        guard isViewLoaded, root != nil, focused != nil else { return }
        let desk = controller.desk
        ground.colors = desk
        // With several chats up, the one you're in (or whose app you're in) stands out.
        let chats = panes.filter { $0.shownSession != nil }, current = focused.shownSession ?? focused.boardOwner
        for pane in panes {
            pane.desk = desk
            pane.othersWouldStay = othersWouldStay(pane)
            pane.stepsBack = chats.count > 1 && pane.shownSession != nil && pane.shownSession != current
            pane.updateUser()
            // An app's little map (with no chat up, there's nothing to arrange).
            pane.deskPosition = chats.contains { $0.shownSession == pane.boardOwner } ? position(ofCard: pane.view) : nil
        }
        placeCards()
        onDeskChange?()
    }

    #if DEBUG
    /// Self-test: how strong the light behind a pane is (0: none).
    func debugLight(_ pane: TerminalStackController) -> Float { ground.light(behind: ObjectIdentifier(pane)) }
    /// Tests: each pane's frame on the desk.
    func debugFrame(_ pane: TerminalStackController) -> NSRect { frame(of: pane) }
    #endif

    /// Hide Apps / Show Apps: a chat's canvases and browsers go, or the same
    /// ones come back.
    func toggleApps(of id: UUID) {
        guard controller.shownCanvases(of: id).isEmpty else { return controller.setBoardHidden(id, true) }
        controller.setBoardHidden(id, false)
        if !controller.shownCanvases(of: id).isEmpty {
            if !panes.contains(where: { $0.shownSession == id }) { controller.selection = .session(id) }
        } else if controller.session(id: id)?.isDesign == true {
            openBoard(ofSession: id)
        } else if let browser = controller.browsers[id]?.last {
            showCanvas(browser.ref, of: id, alone: false)
        }
    }

    /// Close from the strip's ✕ or ⌥⌘W. A canvas closes alone (its row is
    /// unticked). A chat's canvases go with it; with no other pane to keep,
    /// they're put away and it stays.
    func closeFromUser(_ pane: TerminalStackController) {
        if let id = pane.boardOwner, let canvas = pane.app?.ref {
            return controller.closeCanvas(canvas, in: id)   // its pane closes (`syncCanvases`)
        }
        if let id = pane.shownSession, panes.contains(where: { $0.boardOwner == id }) {
            guard othersWouldStay(pane) else { return controller.setBoardHidden(id, true) }
            close(pane)
            return syncCanvases()
        }
        close(pane)
    }

    /// A frame in a chat's artboard strip, or a canvas:// link in its replies:
    /// the board beside the chat `chat`, on that artboard.
    func showArtboard(_ folder: URL, _ artboard: String?, from chat: UUID? = nil) {
        guard let id = chat ?? controller.designSession(forBoard: folder) else {
            presentBoard(folder)
            if let artboard { panes.first { $0.shownBoard?.standardizedFileURL == folder.standardizedFileURL }?.revealArtboard(artboard) }
            return
        }
        adopt(folder, for: id)
        showBoard(folder, artboard, in: id)
    }

    /// A board beside a chat, in place of a canvas open there (the same
    /// board's, else the last): it never adds a column.
    private func showBoard(_ folder: URL, _ artboard: String?, in id: UUID) {
        let board = controller.relativeBoard(folder)
        let page: String? = artboard.flatMap { artboard in
            if case .success(let loaded) = CanvasBoard.load(folder: folder) { loaded.place(artboard)?.page } else { nil }
        }
        let canvas = CanvasRef(board: board, page: page), open = controller.shownCanvases(of: id)
        if !open.contains(where: { $0.matches(canvas) }) {
            if let there = open.first(where: { $0.board == board }) ?? open.last(where: { $0.browser == nil }) {
                controller.replaceCanvas(there, with: canvas, in: id)
            } else {
                controller.openCanvas(canvas, in: id, alone: open.isEmpty)
            }
        }
        if !panes.contains(where: { $0.shownSession == id }) { controller.selection = .session(id) }
        syncCanvases()
        let holder = panes.first { $0.boardOwner == id && $0.app?.ref.matches(canvas) == true }
        if let artboard { holder?.revealArtboard(artboard) } else if let holder { focus(holder) }
    }

    // MARK: Window API (forwarded to the focused pane)

    func teardown() {
        if let m = clickMonitor { NSEvent.removeMonitor(m); clickMonitor = nil }
        panes.forEach { $0.teardown() }
        surfaces.backgroundTasks.stop()
    }

    /// Files opened with the app (Dock, `open -a`): into the toolbar's session.
    @discardableResult
    func insertExternalItems(_ urls: [URL]) -> Bool { toolbarPane?.insertExternalItems(urls) ?? false }

    func queueDraft(_ text: String, urls: [URL], send: Bool, for id: UUID) {
        (panes.first { $0.shownSession == id } ?? focused)?.queueDraft(text, urls: urls, send: send, for: id)
    }

    func dropFiles(_ urls: [URL], on id: UUID) {
        (panes.first { $0.shownSession == id } ?? focused)?.dropFiles(urls, on: id)
    }

    /// Files dragged over the window that would land in session `id`: its pane shows it.
    func showFileDrop(_ shown: Bool, on id: UUID) {
        (panes.first { $0.shownSession == id } ?? focused)?.showFileDrop(shown, for: id)
    }

    /// "Change this" from a diff line in Files, to the session's agent.
    func askAgent(_ text: String, on id: UUID) {
        (panes.first { $0.shownSession == id } ?? focused)?.askAgent(text, on: id)
    }

    /// The pane the toolbar speaks for: the focused one.
    var toolbarPane: TerminalStackController? { focused }

    @objc func revealInFinderClicked() { toolbarPane?.revealInFinderClicked() }
    @objc func stopClicked() { toolbarPane?.stopClicked() }
    @objc func headerRestartClicked() { toolbarPane?.headerRestartClicked() }
    @objc func toggleChatClicked() { toolbarPane?.toggleChatClicked() }
}

extension PaneTreeController: NSToolbarItemValidation {
    func validateToolbarItem(_ item: NSToolbarItem) -> Bool { toolbarPane?.validateToolbarItem(item) ?? false }
    func canPerformSessionAction(_ action: Selector) -> Bool { toolbarPane?.canPerformSessionAction(action) ?? false }
    var chatToggleTitle: String { toolbarPane?.chatToggleTitle ?? "Show as Chat" }
}

/// A way to arrange a chat and its apps on the desk.
nonisolated enum DeskLayout: String, Codable, CaseIterable {
    /// Beside the chat: the first app, the others in a row under it.
    case stack
    case columns
    /// The apps in a row, the chat under them.
    case chatBelow
    /// The chat, the apps in a row under it.
    case chatAbove
    case grid
    /// One app takes most of it, the rest in a column by the chat.
    case focus

    /// The ones that differ with so many apps up.
    static func available(apps: Int) -> [DeskLayout] {
        apps < 1 ? [] : apps < 3 ? [.stack, .columns, .chatBelow, .chatAbove, .focus] : allCases
    }

    func title(apps: Int, large: String) -> String {
        switch self {
        case .stack: apps == 1 ? "Beside the Chat" : "Stacked Beside the Chat"
        case .columns: "Equal Columns"
        case .chatBelow: "Above the Chat"
        case .chatAbove: "Below the Chat"
        case .grid: "Grid"
        case .focus: "Large “\(large)”"
        }
    }
}

/// Cards as splits: 0 is the chat, 1… its apps. Shares empty: equal.
nonisolated indirect enum DeskShape: Equatable {
    case card(Int)
    case split(PaneTreeController.Axis, [DeskShape], [CGFloat])

    static func row(_ cards: [Int]) -> DeskShape {
        cards.count == 1 ? .card(cards[0]) : .split(.horizontal, cards.map(DeskShape.card), [])
    }

    /// Each card's part of the desk (0–1, from the top left), the chat's first.
    var frames: [CGRect] {
        var found: [Int: CGRect] = [:]
        func place(_ shape: DeskShape, in r: CGRect) {
            switch shape {
            case .card(let i): found[i] = r
            case .split(let axis, let kids, let shares):
                var at: CGFloat = 0
                for (i, kid) in kids.enumerated() {
                    let share = shares.isEmpty ? 1 / CGFloat(kids.count) : shares[i]
                    place(kid, in: axis == .horizontal
                        ? CGRect(x: r.minX + at * r.width, y: r.minY, width: share * r.width, height: r.height)
                        : CGRect(x: r.minX, y: r.minY + at * r.height, width: r.width, height: share * r.height))
                    at += share
                }
            }
        }
        place(self, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return found.sorted { $0.key < $1.key }.map(\.value)
    }
}

nonisolated struct DeskArrangement: Codable, Equatable {
    var layout: DeskLayout
    var chatTrailing = false
    /// Over or under its apps, the chat has no side.
    var hasSides: Bool { layout != .chatBelow && layout != .chatAbove }

    /// The chat and `apps` of them; nil: no apps. (A grid takes three.)
    func shape(apps: Int) -> DeskShape? {
        guard apps > 0 else { return nil }
        let others = Array(1...apps)
        func beside(_ chat: DeskShape, _ rest: DeskShape, _ share: CGFloat) -> DeskShape {
            chatTrailing ? .split(.horizontal, [rest, chat], [1 - share, share]) : .split(.horizontal, [chat, rest], [share, 1 - share])
        }
        switch DeskLayout.available(apps: apps).contains(layout) ? layout : .stack {
        case .stack:
            return beside(.card(0), apps == 1 ? .card(1) : .split(.vertical, [.card(1), .row(Array(2...apps))], [0.55, 0.45]), 0.36)
        case .columns: return .row(chatTrailing ? others + [0] : [0] + others)
        case .chatBelow: return .split(.vertical, [.row(others), .card(0)], [0.62, 0.38])
        case .chatAbove: return .split(.vertical, [.card(0), .row(others)], [0.38, 0.62])
        case .grid:
            let top = Array(1..<(apps + 2) / 2)
            return .split(.vertical, [.row(chatTrailing ? top + [0] : [0] + top), .row(Array(((apps + 2) / 2)...apps))], [])
        case .focus:
            return beside(apps == 1 ? .card(0) : .split(.vertical, [.card(0)] + (2...apps).map(DeskShape.card), []), .card(1), 0.28)
        }
    }
}

/// NSSplitView that knows its layout node. Its dividers are the desk between
/// the cards: nothing drawn, wide enough to drag anywhere.
final class PaneSplitView: NSSplitView {
    weak var node: PaneTreeController.Node?
    override var dividerThickness: CGFloat { DeskView.gap }
    override var dividerColor: NSColor { .clear }
    override func drawDivider(in rect: NSRect) {}
}

/// Where on a card something dragged can go.
nonisolated enum DeskZone: CaseIterable {
    case leading, trailing, top, bottom, middle
    /// All of it: there's one thing to do.
    case all

    var edge: PaneTreeController.Edge? {
        switch self { case .leading: .leading; case .trailing: .trailing; case .top: .top; case .bottom: .bottom; default: nil }
    }

    /// Its part of the card (0–1, from the top left).
    var frame: CGRect {
        switch self {
        case .leading: CGRect(x: 0, y: 0, width: 0.235, height: 1)
        case .trailing: CGRect(x: 0.765, y: 0, width: 0.235, height: 1)
        case .top: CGRect(x: 0.25, y: 0, width: 0.5, height: 0.24)
        case .bottom: CGRect(x: 0.25, y: 0.76, width: 0.5, height: 0.24)
        case .middle: CGRect(x: 0.25, y: 0.26, width: 0.5, height: 0.48)
        case .all: CGRect(x: 0, y: 0, width: 1, height: 1)
        }
    }

    /// The zone at a point of the card. With no middle, the nearest edge.
    static func at(_ p: CGPoint, hasMiddle: Bool) -> DeskZone {
        if p.x < 0.24 { return .leading }
        if p.x > 0.76 { return .trailing }
        if p.y < 0.25 { return .top }
        if p.y > 0.75 { return .bottom }
        if hasMiddle { return .middle }
        let away: [(DeskZone, CGFloat)] = [(.leading, p.x), (.trailing, 1 - p.x), (.top, p.y), (.bottom, 1 - p.y)]
        return away.min { $0.1 < $1.1 }!.0
    }
}

/// Over the whole desk while something's dragged to it: the card under the
/// pointer dims, with the places on it by name and the one you'd get lit.
final class DeskDropOverlay: NSView {
    struct Shown: Equatable {
        var card: CGRect
        var zones: [DeskZone: String]
        var lit: DeskZone
    }
    var shown: Shown? { didSet { if shown != oldValue { needsDisplay = true } } }
    var onDragUpdate: ((NSDraggingInfo) -> NSDragOperation)?
    var onDrop: ((NSDraggingInfo) -> Bool)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes(NSPasteboard.PasteboardType.deskItems)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { onDragUpdate?(sender) ?? [] }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { onDragUpdate?(sender) ?? [] }
    var onDragExit: (() -> Void)?
    override func draggingExited(_ sender: NSDraggingInfo?) { shown = nil; onDragExit?() }
    override func draggingEnded(_ sender: NSDraggingInfo) { onDragExit?() }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool { onDrop?(sender) ?? false }

    override func draw(_ dirtyRect: NSRect) {
        guard let shown else { return }
        // Dark enough that the names read over whatever is on the card.
        NSColor(srgbRed: 0.06, green: 0.09, blue: 0.12, alpha: 0.8).setFill()
        NSBezierPath(roundedRect: shown.card, xRadius: DeskView.cardRadius, yRadius: DeskView.cardRadius).fill()
        let centered = NSMutableParagraphStyle()
        centered.alignment = .center
        centered.lineBreakMode = .byTruncatingTail
        for (zone, title) in shown.zones {
            let part = zone.frame, lit = zone == shown.lit
            let r = NSRect(x: shown.card.minX + part.minX * shown.card.width, y: shown.card.minY + part.minY * shown.card.height,
                           width: part.width * shown.card.width, height: part.height * shown.card.height).insetBy(dx: 4, dy: 4)
            let box = NSBezierPath(roundedRect: r.insetBy(dx: 0.75, dy: 0.75), xRadius: 8, yRadius: 8)
            NSColor.controlAccentColor.withAlphaComponent(lit ? 0.85 : 0.22).setFill()
            box.fill()
            box.lineWidth = 1.5
            if !lit { box.setLineDash([5, 4], count: 2, phase: 0) }
            NSColor.controlAccentColor.blended(withFraction: 0.4, of: .white)?.setStroke()
            box.stroke()
            let text = NSAttributedString(string: title, attributes: [.font: NSFont.role(.bodyEmphasis), .paragraphStyle: centered,
                                                                      .foregroundColor: NSColor.white.withAlphaComponent(lit ? 1 : 0.85)])
            let height = ceil(text.size().height)
            text.draw(in: NSRect(x: r.minX + 2, y: r.midY - height / 2, width: r.width - 4, height: height))
        }
    }
}

/// The detail area's root view: accepts what's dragged from the sidebar.
final class PaneDropContainer: NSView {
    /// After each layout (the window resized): the desk follows.
    var onLayout: (() -> Void)?
    override func layout() {
        super.layout()
        onLayout?()
    }
    var onDragUpdate: ((NSDraggingInfo) -> NSDragOperation)?
    var onDragEnd: (() -> Void)?
    var onDrop: ((NSDraggingInfo) -> Bool)?
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { onDragUpdate?(sender) ?? [] }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { onDragUpdate?(sender) ?? [] }
    override func draggingExited(_ sender: NSDraggingInfo?) { onDragEnd?() }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool { onDrop?(sender) ?? false }
    override func concludeDragOperation(_ sender: NSDraggingInfo?) { onDragEnd?() }
}

/// Translucent highlight of where a dropped session will land.
final class DropZoneOverlay: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 2
        updateColors()
    }
    required init?(coder: NSCoder) { fatalError() }
    override func viewDidChangeEffectiveAppearance() { updateColors() }
    private func updateColors() {
        layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.15).cgColor
        layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.6).cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            titlePill?.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        }
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// What dropping does, centered in the zone ("Drop to attach").
    func setTitle(_ title: String, symbol: String) {
        let label = NSTextField(labelWithString: title)
        label.font = .role(.bodyEmphasis)
        label.textColor = .controlAccentColor
        let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = .role(.bodyEmphasis)
        icon.contentTintColor = .controlAccentColor
        let stack = NSStackView(views: [icon, label])
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 14, bottom: 8, right: 14)
        // On a pill of its own: it reads over whatever the zone covers.
        stack.wantsLayer = true
        stack.layer?.cornerRadius = 16
        titlePill = stack
        updateColors()
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([stack.centerXAnchor.constraint(equalTo: centerXAnchor),
                                     stack.centerYAnchor.constraint(equalTo: centerYAnchor)])
    }
    private var titlePill: NSView?
}

/// A window's pane layout as saved: a split (axis, children, their shares) or
/// a leaf (the session it shows, if any).
struct SavedPaneLayout: Codable, Equatable {
    var axis: PaneTreeController.Axis?
    var children: [SavedPaneLayout]?
    var fractions: [CGFloat]?
    var session: UUID?
    /// A Canvas board's folder, relative to the workspace root.
    var board: String?
    /// Its page, and the chat it's beside (nil: opened on its own, or saved
    /// before canvases were a chat's).
    var page: String?
    var owner: UUID?
    /// That chat's browser, and not a board.
    var browser: UUID?
    /// A Files leaf an earlier build saved (Files was a pane then). Only read,
    /// to drop it: `withoutFiles`.
    var files: LegacyFilesLeaf?
    /// How a chat and its apps are arranged (the whole layout's; nil: never picked).
    var arrangement: DeskArrangement?

    struct LegacyFilesLeaf: Codable, Equatable {}

    init(axis: PaneTreeController.Axis? = nil, children: [SavedPaneLayout]? = nil, fractions: [CGFloat]? = nil,
         session: UUID? = nil, board: String? = nil, page: String? = nil, owner: UUID? = nil, browser: UUID? = nil,
         files: LegacyFilesLeaf? = nil) {
        self.axis = axis
        self.children = children
        self.fractions = fractions
        self.session = session
        self.board = board
        self.page = page
        self.owner = owner
        self.browser = browser
        self.files = files
    }

    /// Whether a pane in it shows this session.
    func shows(_ id: UUID) -> Bool { session == id || children?.contains { $0.shows(id) } == true }

    /// The layout with its Files leaves gone: a split left with one child is
    /// that child, the survivors keep their shares (rescaled to fill). Nil when
    /// nothing's left.
    func withoutFiles() -> SavedPaneLayout? {
        guard let axis, let children, !children.isEmpty else { return files == nil ? self : nil }
        let kept = children.indices.compactMap { i in children[i].withoutFiles().map { (i, $0) } }
        guard !kept.isEmpty else { return nil }
        if kept.count == 1 { return kept[0].1 }
        var shares: [CGFloat]?
        if let fractions, fractions.count == children.count {
            let survivors = kept.map { fractions[$0.0] }
            let total = survivors.reduce(0, +)
            if total > 0 { shares = survivors.map { $0 / total } }
        }
        return SavedPaneLayout(axis: axis, children: kept.map(\.1), fractions: shares)
    }
}
