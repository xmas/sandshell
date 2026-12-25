import AppKit
import Combine

/// Something beside a chat on the desk that isn't a chat: a canvas, a browser,
/// and whatever comes next. A pane shows one (`TerminalStackController.show`),
/// and so does a window of its own (`AppWindowController`); the title bar, the
/// sidebar's menu, dragging and full screen all ask it, never which kind it is.
///
/// A new kind: subclass it (what's marked "each kind's own"), give `CanvasRef`
/// a case for it, and make it in `make`.
@MainActor
class DeskApp {
    /// The chat it's beside (nil: opened on its own).
    let owner: UUID?
    private(set) weak var controller: WorkspaceController?
    /// Shown in a window of its own, and not on the desk.
    fileprivate(set) var isInWindow = false
    /// Its name, or anything its title bar says, may have changed.
    var onChange: (() -> Void)?
    /// It went to another part of itself by itself (a canvas, its page); what it was.
    var onMoved: ((CanvasRef) -> Void)?

    init(owner: UUID?, controller: WorkspaceController?) {
        self.owner = owner
        self.controller = controller
    }

    /// The app a chat has open as `ref` (nil: it's gone).
    static func make(_ ref: CanvasRef, of owner: UUID?, in controller: WorkspaceController) -> DeskApp? {
        if let browser = ref.browser { return BrowserApp(browser, owner: owner, controller: controller) }
        return controller.boardFolder(ref.board).map { CanvasApp($0, page: ref.page, owner: owner, controller: controller) }
    }

    // MARK: Each kind's own

    /// "Canvas": what kind of thing it is.
    var kind: String { "App" }
    var symbol: String { "macwindow" }
    /// Its symbol's color (nil: its title bar's).
    var tint: NSColor? { nil }
    /// As its chat keeps it.
    var ref: CanvasRef { preconditionFailure("each kind has its own") }
    /// One of each of these: the same thing opened again is the same app.
    var id: AnyHashable { preconditionFailure("each kind has its own") }
    /// What it's called apart from any chat.
    var title: String { kind }
    /// The folder it works in.
    var folder: URL { preconditionFailure("each kind has its own") }
    /// An agent is using it now.
    var isInUse: Bool { false }
    /// Commands only it has, in its menus.
    var menuItems: [NSMenuItem] { [] }
    /// The file or folder its own window stands for.
    var represented: URL? { nil }

    /// Its view, made the first time it shows; `appear` fills it.
    func makeView() -> NSView { preconditionFailure("each kind has its own") }
    /// It's on screen, or still is: be up to date.
    func appear() {}
    /// Its view left the screen: leave nothing running that only a view needs.
    func disappear() {}
    /// Go to another part of itself.
    func go(to ref: CanvasRef) {}
    /// Its window went into full screen, or out.
    func roomChanged() {}
    /// The same thing, to show in a window of its own.
    func another() -> DeskApp { preconditionFailure("each kind has its own") }

    // MARK: The same for all

    private(set) lazy var view: NSView = { isViewMade = true; return makeView() }()
    private var isViewMade = false

    /// What it's called beside its chat: everywhere the same.
    var name: String { owner.flatMap { controller?.appName(ref, of: $0) } ?? title }

    func putAway() {
        guard isViewMade else { return }
        disappear()
        view.removeFromSuperview()
    }

    /// In a window of its own, full screen; its place on the desk stays.
    func openInWindow() { AppWindowController.show(another()) }
}

/// A board of designs, on a page of it.
final class CanvasApp: DeskApp {
    private let board: URL
    /// The page it's on (nil: not known yet, or an empty board).
    private(set) var page: String?
    private(set) lazy var canvas: CanvasView = {
        let made = CanvasView()
        made.onLoad = { [weak self, weak made] in
            guard let self else { return }
            if let now = made?.pageID, now != self.page {
                let old = self.ref
                self.page = now
                self.onMoved?(old)
            }
            self.onChange?()
        }
        return made
    }()

    init(_ board: URL, page: String? = nil, owner: UUID? = nil, controller: WorkspaceController? = nil) {
        self.board = board
        self.page = page
        super.init(owner: owner, controller: controller)
    }

    override var kind: String { "Canvas" }
    override var symbol: String { "paintpalette" }
    override var tint: NSColor? {
        (owner ?? controller?.designSession(forBoard: board)).flatMap { controller?.session(id: $0)?.designTint?.color }
    }
    override var ref: CanvasRef { CanvasRef(board: controller?.relativeBoard(board) ?? board.lastPathComponent, page: page) }
    override var id: AnyHashable { board.standardizedFileURL }
    override var title: String { canvas.board?.title ?? board.lastPathComponent }
    override var name: String {
        guard let owner else { return title }
        // Beside its chat, by its page; on its own, by its board.
        return (canvas.showsAllPages ? nil : controller?.appName(ref, of: owner)) ?? canvas.stripLabel
    }
    override var folder: URL { board }
    override var represented: URL? { board }
    override var isInUse: Bool { controller?.drawingCanvases.contains { $0.matches(ref) } == true }
    override var menuItems: [NSMenuItem] {
        [NSMenuItem("Reveal in Finder") { [board] in NSWorkspace.shared.activateFileViewerSelecting([board]) }]
    }

    override func makeView() -> NSView { canvas }
    override func appear() { canvas.show(board, page: page, standalone: owner == nil) }
    /// Out of sight it would keep its folder watcher and a web view per
    /// artboard, reloading as the agent drew.
    override func disappear() { canvas.show(nil) }
    override func go(to ref: CanvasRef) { if let page = ref.page { self.page = page; if canvas.board != nil { appear() } } }
    override func roomChanged() { canvas.zoomToFit() }
    override func another() -> DeskApp { CanvasApp(board, page: page, controller: controller) }
}

/// An app in a window of its own, full screen: to look at it big, or on another
/// display, while its chat goes on in the folder's window. One window for each:
/// opening it again brings that window forward.
@MainActor
final class AppWindowController: NSWindowController, NSWindowDelegate {
    private static var open: [AnyHashable: AppWindowController] = [:]

    let app: DeskApp
    private var screenCorners: ScreenCorners?

    /// Open `app` in its window (made full screen), or bring the one it has forward.
    @discardableResult
    static func show(_ app: DeskApp, fullScreen: Bool = true) -> AppWindowController {
        if let there = open[app.id] {
            there.app.go(to: app.ref)
            there.bringForward()
            return there
        }
        let made = AppWindowController(app)
        open[app.id] = made
        made.bringForward()
        if fullScreen, !AutomatedRun.isActive, !AppDelegate.isHostingTests { made.window?.toggleFullScreen(nil) }
        return made
    }

    /// The open app windows.
    static var windows: [AppWindowController] { Array(open.values) }
    static func window(of app: AnyHashable) -> AppWindowController? { open[app] }

    /// On screen and key (made, not shown, under unit tests).
    func bringForward() {
        guard !AppDelegate.isHostingTests else { return }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    private init(_ app: DeskApp) {
        self.app = app
        app.isInWindow = true
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        let frameName = app.kind + "BoardWindow"   // (the canvas's, as it was saved before there were others)
        window.setFrameAutosaveName(frameName)
        super.init(window: window)
        window.delegate = self
        window.takeLook(of: app.controller)
        window.contentView = app.view
        screenCorners = ScreenCorners(window)
        app.onChange = { [weak self] in self?.updateTitle() }
        app.appear()
        updateTitle()
        window.representedURL = app.represented
        if !window.setFrameUsingName(frameName) { window.center() }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private func updateTitle() {
        window?.title = app.title
        window?.subtitle = app.kind
    }

    func windowDidEnterFullScreen(_ notification: Notification) { app.roomChanged() }
    func windowDidExitFullScreen(_ notification: Notification) { app.roomChanged() }

    func windowWillClose(_ notification: Notification) {
        Self.open[app.id] = nil
        app.onChange = nil
        app.putAway()
    }
}
