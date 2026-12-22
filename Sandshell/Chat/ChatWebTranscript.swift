import AppKit
import UniformTypeIdentifiers
import WebKit

/// A chat's transcript: the Remote Control web page (`remote/web`) in its
/// transcript-only mode, fed from the chat's `ChatFeed` as a device's event
/// stream would be. WebKit lays out and paints all the text the page has, and
/// the page checks every patch follows on from the last (else it asks for
/// everything again) — so what the chat has, shows.
///
/// The window has the rest (composer, cards, choosers) — unless it's the
/// whole chat (`wholeChat`, `docs/one-chat-page.md`): then the page's own
/// composer and cards drive it, their commands going to `RemoteRoutes.command`
/// as a device's do. From the page come what a transcript does: open a file
/// (paths the Mac found on disk, `FileLinks`), open a link in the browser,
/// copy, fork from a reply, undo a turn's changes.
@MainActor
final class ChatWebTranscript: NSView {
    static let scheme = "sandshell-web"
    /// The text's column (the composer lines up with it): at most this wide.
    static let readableWidth: CGFloat = 800

    let source: any ChatFeedSource
    /// The page has the composer and cards too (else only the conversation).
    let wholeChat: Bool
    /// The window shows the page's composer, not its own, while the page catches
    /// up with it: in debug builds, or as `SandshellWebComposer` says
    /// (`-SandshellWebComposer NO` for the window's own).
    static var composerInPage: Bool {
        composerInPage(setting: UserDefaults.standard.object(forKey: "SandshellWebComposer") == nil ? nil
                           : UserDefaults.standard.bool(forKey: "SandshellWebComposer"),
                       isTest: AutomatedRun.isActive || AppDelegate.isHostingTests)
    }
    /// The setting wins; with none, a debug build a person runs (the tests
    /// drive the window's own composer).
    static func composerInPage(setting: Bool?, isTest: Bool) -> Bool {
        if let setting { return setting }
        #if DEBUG
        return !isTest
        #else
        return false
        #endif
    }
    private(set) var webView: WKWebView!
    private let relay = Relay()
    private(set) var isReady = false

    /// The session's folder: relative paths in the text resolve against it.
    var workdir: String?
    /// A file path in the text was clicked (with its `:line`, if any).
    var onOpenFile: ((URL, Int?) -> Void)?
    /// Fork the conversation into a new chat, up to and including this reply's text.
    var onFork: ((_ replyText: String) -> Void)? { didSet { sendConfig() } }
    /// "Undo" on a turn's changed-files line.
    var onUndo: ((_ turn: String) -> Void)? { didSet { sendConfig() } }
    /// "Run" on a command in a reply (`!…`, `&…`): it's been copied; put it
    /// in the composer, where Return runs it.
    var onRunCommand: ((_ command: String) -> Void)? { didSet { sendConfig() } }
    /// "Attach Files…" in the page's +: an Open panel (its picks come to `attach`).
    var onAttachFiles: (() -> Void)?
    /// Sign In… on the page's sign-in card.
    var onSignIn: (() -> Void)?
    /// Network Requests… on its network card: the rest of them.
    var onShowNetworkRequests: (() -> Void)?
    /// Maps files to paths the agent can read (`ChatSessionView.resolveFileURLs`).
    var resolveFileURLs: (([URL]) -> [URL])?
    /// Files and pictures the window attached (dropped, pasted, chosen), held
    /// here until the page's message takes them; the page shows their chips.
    private var held: [Held] = []
    private struct Held { let id: String; let attachment: ChatAttachment }
    /// Where Copy puts things (self-tests use their own, not the clipboard).
    var pasteboard = NSPasteboard.general

    /// A design session's board, put away: after each turn that drew on it,
    /// the transcript shows what it drew (a strip of the artboards, in the
    /// session's color). Nil: no strip.
    struct ArtboardStrip: Equatable {
        let color: NSColor
        let board: URL
    }
    var artboardStrip: ArtboardStrip? { didSet { if artboardStrip != oldValue { sendConfig() } } }
    /// The workspace's root: the boards the strip shows are under it.
    var boardRoot: URL?
    /// A frame in the artboard strip was clicked: its board, and the artboard.
    var onShowArtboard: ((URL, String?) -> Void)?

    /// The send button's fill and ink (`#RRGGBB`): the folder's sidebar color.
    var sendAccent: (fill: String, ink: String)? {
        didSet { if sendAccent?.fill != oldValue?.fill || sendAccent?.ink != oldValue?.ink { sendConfig() } }
    }

    /// `wholeChat`: the composer and cards are the page's (only a live chat's).
    init(source: any ChatFeedSource, wholeChat: Bool = false) {
        self.source = source
        self.wholeChat = wholeChat && source is ChatSession
        super.init(frame: .zero)
        relay.owner = self
        let config = WKWebViewConfiguration()
        config.processPool = .app
        config.setURLSchemeHandler(relay, forURLScheme: Self.scheme)
        config.userContentController.addScriptMessageHandler(relay, contentWorld: .page, name: "sandshell")
        // Before the page's own script: it's in the window — the chat, or its transcript alone.
        let classes = ["embedded", "in-window"] + (self.wholeChat ? [] : ["transcript-only"])
        config.userContentController.addUserScript(WKUserScript(
            source: "document.documentElement.classList.add(\(classes.map { "'\($0)'" }.joined(separator: ", ")));",
            injectionTime: .atDocumentStart, forMainFrameOnly: true))
        // Files dropped on it go to the chat (its pane attaches them).
        webView = FileDropForwardingWebView(frame: bounds, configuration: config)
        webView.navigationDelegate = relay
        webView.uiDelegate = relay
        webView.autoresizingMask = [.width, .height]
        // The chat's own background shows through.
        webView.setValue(false, forKey: "drawsBackground")
        webView.pageZoom = ChatTextZoom.scale
        webView.setAccessibilityIdentifier("chat-transcript")
        addSubview(webView)
        webView.load(URLRequest(url: URL(string: "\(Self.scheme)://app/s/\(source.feedID.uuidString)")!))
        source.feed.listen(self) { view, event in
            // A chat nobody can see (another pane's session, a closed
            // window's) doesn't render each update: it catches up when shown.
            guard view.isShowing else { view.missedUpdates = true; return }
            switch event {
            case .state(let now): view.send(now)
            case .patch(let patch): view.send("patch", patch)
            }
        }
        // The text size, and the fonts (Settings ▸ Editor), changed.
        NotificationCenter.default.addObserver(self, selector: #selector(textChanged), name: ChatTextZoom.didChange, object: nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// Updates skipped while it wasn't showing.
    private(set) var missedUpdates = false
    private var isShowing: Bool { window != nil && !isHiddenOrHasHiddenAncestor }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        catchUp()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        catchUp()
    }

    /// Shown again after updates were skipped: everything, as it is now.
    private func catchUp() {
        guard missedUpdates, isShowing else { return }
        missedUpdates = false
        sendState()
    }

    @objc private func textChanged() {
        webView.pageZoom = ChatTextZoom.scale
        sendConfig()
    }

    // MARK: To the page

    /// `window.sandshellReceive(name, data)`, as an event stream would.
    /// One that doesn't arrive leaves the page behind: it gets everything again.
    /// Encoded off the main thread (a long chat's state is megabytes of
    /// JSON), one after another so the page gets them in the order sent.
    private var outbox: Task<Void, Never>?

    private func send(_ name: String, _ value: some Encodable & Sendable) {
        guard isReady else { return }
        let previous = outbox
        outbox = Task { [weak self] in
            await previous?.value
            let script = await Task.detached(priority: .userInitiated) { () -> String? in
                guard let data = try? JSONEncoder().encode(value), let json = String(data: data, encoding: .utf8) else { return nil }
                let safe = json.replacingOccurrences(of: "\u{2028}", with: "\\u2028").replacingOccurrences(of: "\u{2029}", with: "\\u2029")
                // Ends in a value the async call can return (undefined isn't one).
                return "window.sandshellReceive(\"\(name)\", \(safe)); true"
            }.value
            guard let self, self.isReady else { return }
            guard let script else {
                Log.error(.app, "chat transcript: couldn't encode the \(name)")
                return self.resendSoon()
            }
            do {
                _ = try await self.webView.evaluateJavaScript(script)
            } catch {
                Log.error(.app, "chat transcript: the page didn't take the \(name): \(error.localizedDescription)")
                self.resendSoon()
            }
        }
    }

    /// A long chat starts at its latest items (all of them, thousands of
    /// views, made the page slow to open); Show Earlier Messages, the rest.
    static let initialItems = RemoteWire.initialItemLimit
    private(set) var showsEarlier = false

    private func send(_ state: ChatFeed.Snapshot) {
        let chat = source as? ChatSession
        let session = RemoteWire.SessionSummary(id: source.feedID, name: "", agent: chat?.agent.rawValue ?? "",
                                                agentName: chat?.agent.displayName ?? "", folder: "",
                                                phase: state.status.phase, waiting: nil, isCheck: false)
        let shown = showsEarlier ? state.items[...] : state.items.suffix(Self.initialItems)
        send("state", RemoteWire.State(session: session, status: state.status, items: Array(shown),
                                       omitted: state.items.count - shown.count, rev: state.rev))
    }

    /// Every item, not only the latest (the page's Show Earlier Messages).
    func showEarlier() {
        showsEarlier = true
        sendState()
    }

    /// Everything, as a new page (or one that lost its place) starts from.
    fileprivate func sendState() { if isReady { send(source.feed.state()) } }

    private func resendSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.sendState() }
    }

    struct Config: Encodable, Sendable {
        let canFork: Bool
        let canUndo: Bool
        let canRun: Bool
        /// The artboard strip's color (`#RRGGBB`); nil: no strip.
        let artboards: String?
        let replyFont: String
        let messageFont: String
        /// The type scale's three sizes, in points (the page's px; zoom is the view's).
        let sizes: Sizes
        /// `&` lines run on this Mac from here (the window, never a device).
        let canRunOnMac: Bool
        /// Any file can be attached (the Mac holds it: `attach`), not only pictures.
        let canAttachFiles: Bool
        /// What only the Mac's own window does is offered: Sign In…, Show Log,
        /// Network Requests…, and answers that outlast the chat (a browser for
        /// the folder's agents, a host for every sandbox).
        let canUseMac: Bool
        /// Send's fill and ink (`#RRGGBB`), the folder's sidebar color; nil: the page's ink.
        let sendFill: String?
        let sendInk: String?
    }

    struct Sizes: Encodable, Equatable, Sendable {
        let small: CGFloat
        let ui: CGFloat
        let reading: CGFloat

        /// The app's scale (`TypeRole`), which the page's CSS is written in.
        static let app = Sizes(small: TypeRole.meta.pointSize, ui: TypeRole.body.pointSize,
                               reading: TypeRole.reading.pointSize)
    }

    /// What this transcript offers, its fonts and sizes.
    private func sendConfig() {
        send("config", Config(canFork: onFork != nil, canUndo: onUndo != nil, canRun: onRunCommand != nil,
                              artboards: artboardStrip.map { "#" + $0.color.hexString },
                              replyFont: Self.cssFamily(ChatFonts.reply), messageFont: Self.cssFamily(ChatFonts.message),
                              sizes: .app, canRunOnMac: wholeChat, canAttachFiles: wholeChat, canUseMac: wholeChat,
                              sendFill: sendAccent?.fill, sendInk: sendAccent?.ink))
    }

    /// A Settings font family as CSS.
    static func cssFamily(_ family: String) -> String {
        switch family {
        case ChatFonts.system: "-apple-system, system-ui, sans-serif"
        case ChatFonts.newYork: "ui-serif, \"New York\", Georgia, serif"
        default: "\"\(family.replacing("\"", with: "").replacing("\\", with: ""))\", -apple-system, system-ui, sans-serif"
        }
    }

    /// The page is loaded and listening: what it offers, everything, then patches.
    fileprivate func pageReady() {
        isReady = true
        sendConfig()
        sendState()
        sendHeld()
    }

    // MARK: What the window attaches

    /// A held attachment, as the page's chip shows it.
    struct HeldChip: Encodable, Sendable {
        let id: String
        let name: String
        /// A small picture of an image (a `data:` address).
        let url: String?
    }

    /// Add to the page's message (a drop, a paste, the Open panel).
    func attach(_ new: [ChatAttachment]) {
        guard wholeChat, !new.isEmpty else { return }
        held += new.map { a in
            guard case .file(let url) = a.kind, let resolved = resolveFileURLs?([url]).first else { return Held(id: UUID().uuidString, attachment: a) }
            return Held(id: UUID().uuidString, attachment: ChatAttachment(kind: .file(resolved)))
        }
        sendHeld()
    }

    /// What's attached and not sent, handed over (the chat's closing).
    func takeAttachments() -> [ChatAttachment] {
        defer { held = []; sendHeld() }
        return held.map(\.attachment)
    }

    private func sendHeld() {
        guard wholeChat else { return }
        send("held", held.map { h in
            HeldChip(id: h.id, name: h.attachment.displayName,
                     url: ImageThumbnail.png(h.attachment).map { "data:image/png;base64," + $0.base64EncodedString() })
        })
    }

    /// WebKit's page process went (memory pressure, a crash): load the page again.
    fileprivate func pageDied() {
        Log.error(.app, "chat transcript: the page's process ended; loading it again")
        isReady = false
        webView.reload()
    }

    // MARK: Find, print

    /// Edit ▸ Find from anywhere in the page (a subagent's window has only this).
    override func performTextFinderAction(_ sender: Any?) { performFind(sender) }

    /// ⌘F / ⌘G / ⇧⌘G / ⌘E, wherever the keyboard is in the window
    /// (`MainWindowController.performTextFinderAction`): the page's find bar.
    func performFind(_ sender: Any?) {
        let tag = (sender as? NSMenuItem)?.tag ?? (sender as? NSControl)?.tag ?? NSTextFinder.Action.showFindInterface.rawValue
        let action = switch NSTextFinder.Action(rawValue: tag) {
        case .nextMatch?: "next"
        case .previousMatch?: "previous"
        case .hideFindInterface?: "hide"
        case .setSearchString?: "selection"
        default: "show"
        }
        if action == "show", let window, window.firstResponder !== webView {
            keyboardBeforeFind = window.firstResponder
            window.makeFirstResponder(webView)
        }
        webView.evaluateJavaScript("window.sandshellFind?.(\"\(action)\")", completionHandler: nil)
    }

    /// What had the keyboard when ⌘F took it for the find bar (nil: the page).
    private weak var keyboardBeforeFind: NSResponder?

    /// The find bar closed: the keyboard goes back, unless it's moved on since.
    private func findDone() {
        defer { keyboardBeforeFind = nil }
        guard let window, window.firstResponder === webView else { return }
        // A field being edited holds the window's shared editor: the field, then.
        let before = (keyboardBeforeFind as? NSTextView).flatMap { $0.isFieldEditor ? $0.delegate as? NSView : $0 }
            ?? keyboardBeforeFind as? NSView
        guard let before, before.window === window, !before.isHiddenOrHasHiddenAncestor else { return }
        window.makeFirstResponder(before)
    }

    /// File ▸ Print: the whole transcript, paginated.
    func printTranscript() {
        guard let window else { return }
        // The whole of it: its earlier messages shown first.
        if !showsEarlier {
            showEarlier()
            Task { [weak self] in
                await self?.outbox?.value
                try? await Task.sleep(for: .milliseconds(300))   // laid out
                self?.printTranscript()
            }
            return
        }
        let info = (NSPrintInfo.shared.copy() as? NSPrintInfo) ?? NSPrintInfo()
        info.horizontalPagination = .fit
        info.isVerticallyCentered = false
        let operation = webView.printOperation(with: info)
        // WebKit prints nothing from a print view without a size.
        operation.view?.frame = webView.bounds
        operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
    }

    // MARK: From the page

    fileprivate func command(_ name: String, _ body: [String: Any]) async -> (Any?, String?) {
        func ok(_ value: some Encodable) -> (Any?, String?) {
            let data = (try? JSONEncoder().encode(value)) ?? Data("{}".utf8)
            return (["status": 200, "body": String(decoding: data, as: UTF8.self)], nil)
        }
        func ok() -> (Any?, String?) { (["status": 200, "body": "{}"], nil) }
        switch name {
        case "ready": pageReady()
        // It missed a patch, or one didn't apply: everything again.
        case "resync": sendState()
        case "showEarlier": showEarlier()
        case "findDone": findDone()
        case "fileLinks":
            guard let workdir, let text = body["text"] as? String else { return ok(["links": [FileLinks.Link]()]) }
            let code = body["code"] as? [String] ?? []
            // Up to 400 stats an item, every item as a long chat opens: not on the main thread.
            let links = await Task.detached(priority: .userInitiated) { FileLinks.find(in: text, code: code, workdir: workdir) }.value
            return ok(["links": links])
        case "openFile":
            guard let path = body["path"] as? String, path.hasPrefix("/") else { break }
            onOpenFile?(URL(filePath: path), body["line"] as? Int)
        case "openURL":
            guard let url = (body["url"] as? String).flatMap(URL.init(string:)),
                  ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") else { break }
            NSWorkspace.shared.open(url)
        case "copy":
            guard let text = body["text"] as? String else { break }
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            if let html = body["html"] as? String, !html.isEmpty { pasteboard.setString(html, forType: .html) }
        case "fork":
            if let text = body["text"] as? String { onFork?(text) }
        case "undo":
            if let turn = body["turn"] as? String { onUndo?(turn) }
        case "runCommand":
            guard let text = body["text"] as? String, ChatSession.localCommand(text) != nil else { break }
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            onRunCommand?(text)
        case "attachFiles": if wholeChat { onAttachFiles?() }
        case "signIn": if wholeChat { onSignIn?() }
        case "showLog": if wholeChat { NSApp.sendAction(#selector(AppDelegate.showSandshellLog(_:)), to: nil, from: nil) }
        case "showNetworkRequests": if wholeChat { onShowNetworkRequests?() }
        case "pasteFiles": if wholeChat { attach(ComposerTextView.attachments(from: pasteboard)) }
        case "detach":
            held.removeAll { $0.id == body["id"] as? String }
            sendHeld()
        case "complete":
            // What a `/…` or `@…` being typed could be (the page's, as a device's).
            guard wholeChat, let chat = source as? ChatSession else { break }
            let response = await RemoteRoutes.complete(body["token"] as? String ?? "", in: chat)
            return (["status": response.status, "body": String(decoding: response.body, as: UTF8.self)], nil)
        case "artboards":
            // Files a turn wrote → the artboards they are, on this chat's board.
            guard let strip = artboardStrip, let paths = body["paths"] as? [String] else {
                return ok(["artboards": [CanvasBoard.Written]()])
            }
            return ok(["artboards": CanvasBoard.written(Array(paths.prefix(64)), on: strip.board)])
        case "showArtboard":
            guard let strip = artboardStrip else { break }
            onShowArtboard?(strip.board, body["id"] as? String)
        case "showImage":
            // A picture clicked in the chat: over the whole window.
            guard let item = body["item"] as? String, let index = body["index"] as? Int,
                  let data = source.image(item: item, index: index), let image = NSImage(data: data),
                  let window = webView.window else { break }
            PictureOverlay.show(image, in: window)
        case "showCanvas":
            // A canvas:// link in a reply: the workspace's board by its folder's name.
            guard let root = boardRoot, let name = body["board"] as? String, let folder = Self.board(named: name, root: root)
            else { break }
            onShowArtboard?(folder, body["id"] as? String)
        default:
            // The chat's own commands (send, cancel, answers, mode, model):
            // the same as a device's, with what only the window may do.
            // (What you're working on is this page's even over the window's own composer.)
            guard wholeChat || name == "workingOn", let chat = source as? ChatSession else { return (nil, "Not a command: \(name)") }
            let text = body["text"] as? String ?? ""
            if name == "send", case .mac? = ChatSession.localCommand(text),
               !ChatSessionView.confirmMacCommands(in: window) {
                sendHeld()   // what it held is still there
                return (["status": 409, "body": #"{"error":"Not run"}"#], nil)
            }
            let fields = body.filter { $0.key != "name" && $0.key != "body" }
            let data = (try? JSONSerialization.data(withJSONObject: fields)) ?? Data("{}".utf8)
            // Its message takes what the window attached (put back if it didn't go).
            let ids = name == "send" ? body["held"] as? [String] ?? [] : []
            let taken = held.filter { ids.contains($0.id) }
            // One taken off the queue to edit: what it had attached is held here again.
            let editing = name == "unqueue" && body["edit"] as? Bool == true
                ? chat.queue.items.first { $0.id.uuidString == body["id"] as? String } : nil
            let response = RemoteRoutes.command(name, body: data, sends: sends, onMac: true,
                                                attached: taken.map(\.attachment)) { chat }
            if let editing, response.status == 200 {
                held += RemoteHub.unmentioned(editing, in: chat).map { Held(id: UUID().uuidString, attachment: $0) }
                sendHeld()
            }
            if !ids.isEmpty {
                if response.status == 200 { held.removeAll { ids.contains($0.id) } }
                sendHeld()
            }
            return (["status": response.status, "body": String(decoding: response.body, as: UTF8.self)], nil)
        }
        return ok()
    }

    /// The page's sends, by its message ids (a send tried again isn't sent twice).
    private let sends = RemoteHub.SendLog()

    /// The keyboard to the page's composer (or its open question).
    func focusComposer() {
        window?.makeFirstResponder(webView)
        webView.evaluateJavaScript("window.sandshellFocusComposer?.(); true", completionHandler: nil)
    }

    /// A board in the workspace by its folder's name (`.sandshell/canvas/<name>`),
    /// if it's one: a plain name, and a board.json in it.
    static func board(named name: String, root: URL) -> URL? {
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/") else { return nil }
        let folder = CanvasBoard.boardsFolder(root: root).appending(path: name, directoryHint: .isDirectory)
        return FileManager.default.fileExists(atPath: folder.appending(path: CanvasBoard.fileName).path(percentEncoded: false))
            ? folder : nil
    }

    /// The page's files, and the transcript's images at the addresses the page uses.
    fileprivate func serve(_ url: URL) -> (data: Data, type: String)? {
        let parts = url.path(percentEncoded: false).split(separator: "/").map(String.init)
        if parts.count == 6, parts[0] == "api", parts[1] == "sessions", parts[3] == "images", let index = Int(parts[5]) {
            return source.image(item: parts[4], index: index).map { ($0, "application/octet-stream") }
        }
        // The artboard strip's pages (and what they load beside them): this
        // chat's board's folder, nothing outside it.
        if parts.count >= 3, parts[0] == "board", let board = artboardStrip?.board.standardizedFileURL,
           parts[1] == board.lastPathComponent {
            let file = board.appending(path: parts.dropFirst(2).joined(separator: "/")).standardizedFileURL
            let base = board.path(percentEncoded: false)
            guard file.path(percentEncoded: false).hasPrefix(base.hasSuffix("/") ? base : base + "/"),
                  let data = try? Data(contentsOf: file) else { return nil }
            return (data, RemoteRoutes.contentType(file.pathExtension))
        }
        guard let root = RemoteRoutes.webRoot?.standardizedFileURL else { return nil }
        let name = parts.isEmpty || parts.first == "s" ? "index.html" : parts.joined(separator: "/")
        let file = root.appending(path: name).standardizedFileURL
        guard file.path(percentEncoded: false).hasPrefix(root.path(percentEncoded: false)),
              let data = try? Data(contentsOf: file) else { return nil }
        return (data, RemoteRoutes.contentType(file.pathExtension))
    }

    #if DEBUG
    /// The transcript as the page shows it.
    func debugTranscriptText() async -> String {
        (try? await webView.evaluateJavaScript("document.getElementById('transcript').innerText") as? String) ?? ""
    }
    /// Runs `script` (a function body) in the page; its result if it's a Bool.
    func debugRun(_ script: String) async -> Bool? {
        (try? await webView.callAsyncJavaScript(script, contentWorld: .page)) as? Bool
    }
    func debugValue(_ script: String) async -> Any? {
        try? await webView.callAsyncJavaScript(script, contentWorld: .page)
    }
    /// The text's column, as the page lays it out (in this view).
    func debugTextColumn() async -> NSRect {
        let js = """
            const t = document.getElementById('transcript'), cs = getComputedStyle(t);
            const inner = t.clientWidth - parseFloat(cs.paddingLeft) - parseFloat(cs.paddingRight);
            const w = Math.min(inner, 800);
            return [t.getBoundingClientRect().left + parseFloat(cs.paddingLeft) + (inner - w) / 2, w];
            """
        guard let r = await debugValue(js) as? [Double], r.count == 2 else { return .zero }
        let zoom = webView.pageZoom
        return NSRect(x: r[0] * zoom, y: 0, width: r[1] * zoom, height: bounds.height)
    }
    /// Waits until the page has loaded and shows what the source has.
    func debugSettled(timeout: TimeInterval = 10) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if isReady, await debugRun("return state.rev !== null && !state.resyncing") == true {
                let want = RemoteWire.items(source.items, session: source.feedID).map(\.id)
                if let shown = await debugValue("return state.order") as? [String], shown == want { return true }
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }
    #endif

    /// WebKit keeps its handlers: this one holds the view weakly.
    private final class Relay: NSObject, WKScriptMessageHandlerWithReply, WKURLSchemeHandler, WKNavigationDelegate,
                               WKUIDelegate {
        weak var owner: ChatWebTranscript?

        /// The page's file input (+ ▸ Attach Images…): an Open panel on the window.
        func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                     initiatedByFrame frame: WKFrameInfo) async -> [URL]? {
            guard frame.isMainFrame, let window = webView.window else { return nil }
            let panel = NSOpenPanel()
            panel.allowsMultipleSelection = parameters.allowsMultipleSelection
            panel.canChooseDirectories = false
            panel.allowedContentTypes = [.image]
            if let workdir = owner?.workdir { panel.directoryURL = URL(filePath: workdir, directoryHint: .isDirectory) }
            panel.prompt = "Attach"
            return await panel.beginSheetModal(for: window) == .OK ? panel.urls : nil
        }

        /// The page's `prompt()` (the chooser's Other model id…): an alert with a
        /// field, on the window. Its first paragraph is the title, the rest the text.
        func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                     defaultText: String?, initiatedByFrame frame: WKFrameInfo) async -> String? {
            guard frame.isMainFrame, let window = webView.window else { return nil }
            let parts = prompt.components(separatedBy: "\n\n")
            let alert = NSAlert()
            alert.messageText = parts[0]
            alert.informativeText = parts.dropFirst().joined(separator: "\n\n")
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 22))
            field.stringValue = defaultText ?? ""
            alert.accessoryView = field
            alert.addButton(withTitle: "OK")
            alert.addButton(withTitle: "Cancel")
            alert.window.initialFirstResponder = field
            return await alert.beginSheetModal(for: window) == .alertFirstButtonReturn ? field.stringValue : nil
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { owner?.pageDied() }

        /// Only the page itself loads here; a link goes to the browser. An
        /// artboard in the strip (a frame) stays on its board's pages.
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            if action.targetFrame?.isMainFrame == false {
                return action.request.url?.scheme == ChatWebTranscript.scheme || action.request.url?.scheme == "about"
                    ? .allow : .cancel
            }
            guard let url = action.request.url, url.scheme != ChatWebTranscript.scheme else { return .allow }
            if ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") { NSWorkspace.shared.open(url) }
            return .cancel
        }

        func userContentController(_ controller: WKUserContentController,
                                   didReceive message: WKScriptMessage) async -> (Any?, String?) {
            // Only the transcript's own page: an artboard's (a frame in the strip) is the agent's.
            guard message.frameInfo.isMainFrame, let owner, let body = message.body as? [String: Any],
                  let name = body["name"] as? String else {
                return (nil, "Not a command")
            }
            // Its fields: in `body` as JSON (as a device's POST), or alongside the name.
            var fields = body
            if let json = body["body"] as? String, let data = json.data(using: .utf8),
               let decoded = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                fields.merge(decoded) { $1 }
            }
            return await owner.command(name, fields)
        }

        func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
            guard let url = task.request.url, let found = owner?.serve(url) else {
                task.didFailWithError(URLError(.fileDoesNotExist))
                return
            }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": found.type])!
            task.didReceive(response)
            task.didReceive(found.data)
            task.didFinish()
        }

        func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
    }
}

/// A picture from a chat, over the whole window (clicked in the transcript):
/// as large as the window allows, on a dark ground. Esc, the ✕ or a click
/// beside it closes it, and the window's focus goes back where it was.
final class PictureOverlay: NSView {
    private let imageView = NSImageView()
    private weak var previousResponder: NSResponder?

    static func show(_ image: NSImage, in window: NSWindow) {
        guard let content = window.contentView else { return }
        for open in content.subviews.compactMap({ $0 as? PictureOverlay }) { open.close() }
        let overlay = PictureOverlay(image: image)
        overlay.previousResponder = window.firstResponder
        overlay.frame = content.bounds
        overlay.autoresizingMask = [.width, .height]
        content.addSubview(overlay, positioned: .above, relativeTo: nil)
        window.makeFirstResponder(overlay)
    }

    private init(image: NSImage) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.88).cgColor
        setAccessibilityRole(.group)
        setAccessibilityLabel("Picture")

        imageView.image = image
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.setAccessibilityLabel("Picture from the chat")
        imageView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(imageView)

        let close = NSButton.symbol("xmark", label: "Close", pointSize: 15, weight: .bold, tint: .white,
                                    size: NSSize(width: 36, height: 36), target: self, action: #selector(closeClicked),
                                    id: "picture-close")
        close.toolTip = "Close (Esc)"
        close.wantsLayer = true
        close.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.18).cgColor
        close.layer?.cornerRadius = 18
        close.translatesAutoresizingMaskIntoConstraints = false
        addSubview(close)

        NSLayoutConstraint.activate([
            imageView.topAnchor.constraint(equalTo: topAnchor, constant: 64),
            imageView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -32),
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 32),
            imageView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -32),
            close.topAnchor.constraint(equalTo: topAnchor, constant: 16),
            close.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            close.widthAnchor.constraint(equalToConstant: 36),
            close.heightAnchor.constraint(equalToConstant: 36),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    /// Esc.
    override func cancelOperation(_ sender: Any?) { close() }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { close() } else { super.keyDown(with: event) }
    }

    /// A click beside the picture closes it; one on it doesn't.
    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if !Self.fitted(imageView.image?.size ?? .zero, in: imageView.frame).contains(point) { close() }
    }

    /// The rect an image of `size` takes, fitted into `box` (up or down, centered).
    static func fitted(_ size: NSSize, in box: NSRect) -> NSRect {
        guard size.width > 0, size.height > 0 else { return .zero }
        let scale = min(box.width / size.width, box.height / size.height)
        let fitted = NSSize(width: size.width * scale, height: size.height * scale)
        return NSRect(x: box.midX - fitted.width / 2, y: box.midY - fitted.height / 2,
                      width: fitted.width, height: fitted.height)
    }

    @objc private func closeClicked() { close() }

    func close() {
        let window = self.window
        removeFromSuperview()
        if let previousResponder, let window { window.makeFirstResponder(previousResponder) }
    }
}
