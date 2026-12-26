import AppKit
import WebKit

/// The web view of a browser: its agent's clicks and keys are Mac events sent
/// straight to it, so a page can't tell them from yours; yours take it back.
final class BrowserWebView: WKWebView {
    /// An agent's event is being sent (they're sent synchronously).
    var isSynthesizing = false
    /// You clicked or typed in the page.
    var onTouched: (() -> Void)?
    /// An agent clicked: menus it opens stay shut until then (they'd open on
    /// your screen, and hold the app until you chose).
    var quietUntil = Date.distantPast

    private func touched() {
        guard !isSynthesizing else { return }
        touchedAt = .now
        onTouched?()
    }
    /// When you last clicked or typed in it yourself.
    private(set) var touchedAt: Date?
    override func mouseDown(with event: NSEvent) { touched(); super.mouseDown(with: event) }
    override func rightMouseDown(with event: NSEvent) { touched(); super.rightMouseDown(with: event) }
    override func keyDown(with event: NSEvent) { touched(); super.keyDown(with: event) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { isSynthesizing || super.acceptsFirstMouse(for: event) }

    /// Its room changed: the pane was dragged wider, or it went to a window of its own.
    var onResized: (() -> Void)?
    override func setFrameSize(_ newSize: NSSize) {
        let old = frame.size
        super.setFrameSize(newSize)
        if newSize != old { onResized?() }
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onResized?()
    }

    /// View ▸ Make Text Bigger, Smaller, Actual Size (⌘+ ⌘− ⌘0), while the page
    /// has the keys: the page's, as in any browser.
    var onZoom: ((BrowserPage.ZoomStep) -> Void)?
    @objc func makeTextBigger(_ sender: Any?) { onZoom?(.bigger) }
    @objc func makeTextSmaller(_ sender: Any?) { onZoom?(.smaller) }
    @objc func makeTextActualSize(_ sender: Any?) { onZoom?(.actual) }

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        if Date() < quietUntil { menu.removeAllItems() } else { super.willOpenMenu(menu, with: event) }
    }
}

/// One browser: a page, its frames, console and dialogs, and what an agent
/// can do with it. It's in the pane that shows it, or in a window off screen,
/// where it works just the same.
@MainActor
final class BrowserPage: NSObject, ObservableObject, Identifiable {
    struct Problem: LocalizedError, Equatable {
        var message: String
        var errorDescription: String? { message }
        init(_ message: String) { self.message = message }
    }

    /// The page's alert, confirm or prompt, waiting for an answer.
    struct Dialog {
        enum Kind { case alert, confirm, prompt }
        var kind: Kind
        var message: String
        var suggestion = ""
        fileprivate var answer: (String?) -> Void

        var summary: String {
            let what = switch kind { case .alert: "says"; case .confirm: "asks to confirm"; case .prompt: "asks for text" }
            return "The page \(what): “\(message)”. Answer with `sandshell-browser dialog accept\(kind == .prompt ? " <text>" : "")`"
                + (kind == .alert ? "." : " or `dialog dismiss`.")
        }
    }

    /// Something an agent is about to touch, in the view's points.
    struct Pointer: Equatable { var rect: CGRect; var label: String; var id = UUID() }

    struct Entry: Equatable { var level: String; var text: String }

    /// Our scripts' world: a page never sees them.
    static let world = WKContentWorld.world(name: "Sandshell")
    static let offscreenSize = CGSize(width: 1280, height: 800)
    static let entriesKept = 400
    /// Pictures an agent reads: no longer side than this, in pixels.
    static let longestSide: CGFloat = 1600

    let id: UUID
    let web: BrowserWebView
    @Published private(set) var title = ""
    @Published private(set) var url: URL?
    @Published private(set) var isLoading = false
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    /// Why the last page didn't load.
    @Published private(set) var failure: String?
    @Published private(set) var dialog: Dialog?
    @Published private(set) var pointer: Pointer?
    /// How big the page is drawn now (1: its actual size).
    @Published private(set) var scale: CGFloat = 1
    @Published private(set) var zoom = Zoom.automatic

    /// An agent is using it (`BrowserHub.drivers`): what a page starts then
    /// is refused where it would land on the user.
    var isDriven: () -> Bool = { false }
    var onTouched: (() -> Void)? { get { web.onTouched } set { web.onTouched = newValue } }
    /// The page went somewhere, or is called something new.
    var onMoved: (() -> Void)?
    /// A link or script wants a page of its own.
    var onPopup: ((WKWebViewConfiguration) -> BrowserPage?)?
    var onClosed: (() -> Void)?
    /// A download finished: its file, and its name.
    var onDownload: ((URL, String) -> Void)?

    private(set) var reach: BrowserReach
    private(set) var rules: WKContentRuleList?
    private var frames: [String: WKFrameInfo] = [:]
    private var topFrame: String?
    private var parents: [String: String] = [:]
    /// Which frame each range of numbers in the last `read` is from.
    private var refs: [(range: ClosedRange<Int>, frame: String?)] = []
    private var entries: [Entry] = []
    private var seen: [Bool: Int] = [:]
    private var uploads: [URL]?
    private var downloads: [ObjectIdentifier: (file: URL, name: String)] = [:]
    private var observations: [NSKeyValueObservation] = []
    private var waiting: [UUID: (Result<String, Problem>) -> Void] = [:]
    private lazy var offscreen = Self.makeOffscreenWindow()

    /// `configuration`: the one WebKit hands a popup (it must be used).
    init(id: UUID = UUID(), reach: BrowserReach, dataStore: WKWebsiteDataStore, configuration: WKWebViewConfiguration? = nil) {
        self.id = id
        self.reach = reach
        let config = configuration ?? WKWebViewConfiguration()
        if configuration == nil { config.websiteDataStore = dataStore }
        let content = WKUserContentController()   // a popup's would be its opener's
        config.userContentController = content
        config.preferences.isElementFullscreenEnabled = false
        content.addUserScript(WKUserScript(source: BrowserScripts.frame, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: Self.world))
        content.addUserScript(WKUserScript(source: BrowserScripts.console, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
        web = BrowserWebView(frame: CGRect(origin: .zero, size: Self.offscreenSize), configuration: config)
        super.init()
        let messages = Messages(page: self)   // WebKit keeps its handlers: not the page itself
        content.add(messages, contentWorld: Self.world, name: "sandshellFrame")
        content.add(messages, contentWorld: .page, name: "sandshellConsole")
        web.isInspectable = true
        web.allowsBackForwardNavigationGestures = true
        web.allowsMagnification = true
        web.onResized = { [weak self] in self?.resized() }
        web.onZoom = { [weak self] in self?.zoom($0) }
        web.navigationDelegate = self
        web.uiDelegate = self
        observations = [
            web.observe(\.title) { [weak self] web, _ in MainActor.assumeIsolated { self?.title = web.title ?? ""; self?.onMoved?() } },
            web.observe(\.url) { [weak self] web, _ in MainActor.assumeIsolated { self?.url = web.url; self?.onMoved?() } },
            web.observe(\.isLoading) { [weak self] web, _ in
                MainActor.assumeIsolated {
                    self?.isLoading = web.isLoading
                    if !web.isLoading { self?.measureSoon() }
                }
            },
            web.observe(\.canGoBack) { [weak self] web, _ in MainActor.assumeIsolated { self?.canGoBack = web.canGoBack } },
            web.observe(\.canGoForward) { [weak self] web, _ in MainActor.assumeIsolated { self?.canGoForward = web.canGoForward } },
        ]
    }

    // MARK: Where it's drawn

    private static func makeOffscreenWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -20_000, y: 0), size: offscreenSize),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isExcludedFromWindowsMenu = true
        window.ignoresMouseEvents = true
        // Nothing to see wherever it is: macOS can bring a window from off screen
        // onto it (over a full screen one, say). A page goes on in it all the same.
        window.alphaValue = 0
        window.animationBehavior = .none
        // Transient: Mission Control leaves it out (it brings in windows from off screen).
        window.collectionBehavior = [.transient, .ignoresCycle, .fullScreenNone]
        return window
    }

    var isOffscreen: Bool { web.window == nil || web.window === offscreen }

    /// Keep it working while nothing shows it.
    func goOffscreen() {
        guard let content = offscreen.contentView else { return }
        // Still light or dark as the window it was in.
        offscreen.appearanceSource = web.window.flatMap { $0 === offscreen ? nil : $0 } ?? offscreen.appearanceSource ?? NSApp
        web.removeFromSuperview()
        web.autoresizingMask = [.width, .height]
        web.frame = content.bounds
        content.addSubview(web)
        offscreen.orderBack(nil)
    }

    /// A pane has it: nothing is left in the window off screen, so it goes.
    func cameOnscreen() { if web.window !== offscreen { offscreen.orderOut(nil) } }

    /// For tests: the window off screen.
    var offscreenWindow: NSWindow { offscreen }

    /// For an agent's command: in a window, and not pinched larger, so a point
    /// of its picture is that point of the page.
    /// In a tab behind another, WebKit would hold the page still: off screen it
    /// goes on, and its pane has it back with its tab (`WebContainer.Holder`).
    private func ensureWindow() {
        if web.window == nil || web.window?.isBehindAnotherTab == true { goOffscreen() }
        if web.magnification != 1 { web.magnification = 1 }
    }

    // MARK: How big it's drawn

    /// `automatic`: its actual size, unless it's made at a fixed width its view
    /// hasn't room for and won't scroll there (a mockup, a slide), when it's
    /// drawn to fit. `fit`: any page wider than its view is.
    enum Zoom: Equatable { case automatic, fit, by(CGFloat) }
    enum ZoomStep { case bigger, smaller, actual, fit }
    static let zoomLevels: [CGFloat] = [0.25, 0.33, 0.5, 0.67, 0.75, 0.9, 1, 1.1, 1.25, 1.5, 1.75, 2, 2.5, 3]
    /// The width the page needs, once known (nil: it follows its view's).
    private var neededWidth: CGFloat?
    private var measuring: Task<Void, Never>?

    func zoom(_ step: ZoomStep) {
        neededWidth = nil
        switch step {
        case .bigger: zoom = .by(Self.zoomLevels.first { $0 > web.pageZoom + 0.01 } ?? Self.zoomLevels.last!)
        case .smaller: zoom = .by(Self.zoomLevels.last { $0 < web.pageZoom - 0.01 } ?? Self.zoomLevels[0])
        case .actual: zoom = .by(1)
        case .fit: zoom = .fit
        }
        web.magnification = 1
        applyZoom()
        measureSoon()
    }

    /// Off screen it's always its actual size: an agent picks the view's size
    /// there, to see what the page does at it.
    private func applyZoom() {
        let now: CGFloat = if case .by(let by) = zoom { by } else if isOffscreen { 1 } else {
            neededWidth.map { max(0.1, min(1, web.bounds.width / $0)) } ?? 1
        }
        if abs(web.pageZoom - now) > 0.0005 { web.pageZoom = now }
        // (Said after: this can run while SwiftUI lays the view out.)
        if scale != now { Task { [weak self] in if let self { self.scale = self.web.pageZoom } } }
    }

    private func resized() {
        applyZoom()
        if neededWidth == nil { measureSoon() }
    }

    /// See what width the page needs, once it has settled at its new size.
    private func measureSoon() {
        measuring?.cancel()
        guard !isOffscreen else { return }
        measuring = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            if !Task.isCancelled { await self?.measure() }
        }
    }

    private func measure() async {
        guard !isOffscreen, dialog == nil, !web.isLoading, neededWidth == nil else { return }
        let fits = zoom == .fit
        guard let width = try? await run(Double.self, BrowserScripts.neededWidth, ["whole": fits]),
              !Task.isCancelled, (zoom == .fit) == fits else { return }
        // (0: it follows its view.)
        neededWidth = width > 0 ? width : nil
        applyZoom()
    }

    func close() {
        measuring?.cancel()
        answerDialog(nil)
        finishWaiting(Problem("The browser was closed."))
        web.stopLoading()
        web.navigationDelegate = nil
        web.uiDelegate = nil
        web.configuration.userContentController.removeAllScriptMessageHandlers()
        web.removeFromSuperview()
        offscreen.orderOut(nil)
        offscreen.close()
    }

    // MARK: Going places

    /// Its limits are on (or it has none).
    var isLimited: Bool { rules != nil || reach.contentRules == nil }

    /// Where it may go from now on. Throws, and loads nothing, if the rules
    /// that keep it there can't be made.
    func setReach(_ reach: BrowserReach) async throws {
        if reach == self.reach, isLimited { return }
        var list: WKContentRuleList?
        if let json = reach.contentRules {
            list = try await WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: "browser-\(id.uuidString)", encodedContentRuleList: json)
            guard list != nil else { throw Problem("Sandshell couldn't limit the browser to the public web, so it wasn't opened.") }
        }
        use(reach, rules: list)
    }

    /// The same limits as the page that opened this one.
    func use(_ reach: BrowserReach, rules: WKContentRuleList?) {
        self.reach = reach
        self.rules = rules
        web.configuration.userContentController.removeAllContentRuleLists()
        if let rules { web.configuration.userContentController.add(rules) }
    }

    func load(_ address: URL) throws {
        let url: URL
        switch reach.resolve(address) {
        case .success(let to): url = to
        case .failure(let refusal): throw Problem(refusal.message)
        }
        ensureWindow()
        failure = nil
        if url.isFileURL {
            var folder = url.deletingLastPathComponent()
            if case .sandbox(let root, _) = reach { folder = URL(filePath: root.realPath, directoryHint: .isDirectory) }
            web.loadFileURL(url, allowingReadAccessTo: folder)
        } else {
            web.load(URLRequest(url: url))
        }
    }

    func back() { web.goBack() }
    func forward() { web.goForward() }
    func reload() { failure = nil; web.reload() }
    func stop() { web.stopLoading() }

    /// Waits for what an action set off.
    func settle(_ seconds: Double = 15) async {
        try? await Task.sleep(for: .milliseconds(300))
        let end = Date().addingTimeInterval(seconds)
        while web.isLoading, dialog == nil, Date() < end, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(50)) }
    }

    // MARK: Scripts

    /// A script's answer. Nothing answers while a dialog is up, so one that
    /// opens meanwhile ends the wait.
    private func run(_ body: String, _ arguments: [String: Any] = [:], frame: String? = nil,
                     world: WKContentWorld = world, seconds: Double = 10) async throws -> String {
        if let dialog { throw Problem(dialog.summary) }
        var info: WKFrameInfo?
        if let frame, frame != topFrame {
            guard let known = frames[frame] else { throw Problem("That part of the page is gone. Run `sandshell-browser read` again.") }
            info = known
        }
        let key = UUID()
        let result: Result<String, Problem> = await withCheckedContinuation { continuation in
            waiting[key] = { continuation.resume(returning: $0) }
            web.callAsyncJavaScript(body, arguments: arguments, in: info, in: world) { [weak self] result in
                switch result {
                case .success(let value): self?.finish(key, .success(value as? String ?? "null"))
                case .failure(let error):
                    let said = (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String
                    self?.finish(key, .failure(Problem(said ?? error.localizedDescription)))
                }
            }
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(seconds))
                self?.finish(key, .failure(Problem("The page didn't answer within \(Int(seconds)) seconds.")))
            }
        }
        return try result.get()
    }

    private func finish(_ key: UUID, _ result: Result<String, Problem>) { waiting.removeValue(forKey: key)?(result) }
    private func finishWaiting(_ problem: Problem) { for key in Array(waiting.keys) { finish(key, .failure(problem)) } }

    private func run<T: Decodable>(_ type: T.Type, _ body: String, _ arguments: [String: Any] = [:], frame: String? = nil) async throws -> T {
        let json = try await run(body, arguments, frame: frame)
        guard let value = try? JSONDecoder().decode(T.self, from: Data(json.utf8)) else { throw Problem("The page changed while it was being read. Try again.") }
        return value
    }

    /// Run an agent's own code in the page.
    func eval(_ code: String) async throws -> String {
        ensureWindow()
        do { return try await run(BrowserScripts.eval(code, statements: false), world: .page, seconds: 30) } catch let problem as Problem {
            guard problem.message.hasPrefix("SyntaxError") else { throw problem }
            return try await run(BrowserScripts.eval(code, statements: true), world: .page, seconds: 30)
        }
    }

    // MARK: Looking

    func read() async throws -> BrowserScripts.Outline {
        ensureWindow()
        refs = []
        var top = try await outline(of: nil, start: 0, depth: 0)
        top.count = refs.map(\.range.upperBound).max() ?? 0
        return top
    }

    /// A frame's outline, with its own frames' where they are in it.
    private func outline(of frame: String?, start: Int, depth: Int) async throws -> BrowserScripts.Outline {
        var page = try await run(BrowserScripts.Outline.self, BrowserScripts.outline,
                                 ["start": start, "mark": BrowserScripts.frameMark], frame: frame)
        if page.count > start { refs.append((start + 1...page.count, frame)) }
        var lines: [String] = [], next = page.count
        for line in page.lines {
            guard line.hasPrefix(BrowserScripts.frameMark) else { lines.append(line); continue }
            let child = String(line.dropFirst(BrowserScripts.frameMark.count))
            guard depth < 4, let inner = try? await outline(of: child, start: next, depth: depth + 1) else { continue }
            next = max(next, inner.count)
            if !inner.lines.isEmpty { lines += ["--- frame \(inner.address) ---"] + inner.lines + ["--- end of frame ---"] }
        }
        page.lines = lines
        page.count = next
        return page
    }

    func hasText(_ text: String) async throws -> Bool {
        ensureWindow()
        for frame in [nil] + childFrames {
            if (try? await run(Bool.self, BrowserScripts.hasText, ["text": text], frame: frame)) == true { return true }
            if let dialog { throw Problem(dialog.summary) }
        }
        return false
    }

    private var childFrames: [String?] { frames.keys.filter { $0 != topFrame && parents[$0] != nil }.sorted() }

    /// A picture as PNG: what's showing, or the whole page.
    func picture(full: Bool) async throws -> (data: Data, size: CGSize) {
        ensureWindow()
        if let dialog { throw Problem(dialog.summary) }
        let image: NSImage
        if full {
            let pdf = try await web.pdf(configuration: WKPDFConfiguration())
            guard let page = NSPDFImageRep(data: pdf) else { throw Problem("The page couldn't be drawn.") }
            image = NSImage(size: page.bounds.size)
            image.addRepresentation(page)
        } else {
            image = try await web.takeSnapshot(configuration: nil)
        }
        // A point of the page is a pixel of the picture, so x,y in it can be clicked.
        let limit = full ? Self.longestSide * 3 : Self.longestSide
        let scale = min(1, limit / max(image.size.width, image.size.height, 1))
        let width = Int(image.size.width * scale), height = Int(image.size.height * scale)
        guard width > 0, height > 0,
              let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
                                            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { throw Problem("The page has no size to draw.") }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        image.draw(in: NSRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.restoreGraphicsState()
        guard let data = bitmap.representation(using: .png, properties: [:]) else { throw Problem("The picture couldn't be saved.") }
        return (data, CGSize(width: width, height: height))
    }

    private func add(_ entry: Entry) {
        entries.append(entry)
        guard entries.count > Self.entriesKept else { return }
        let extra = entries.count - Self.entriesKept
        entries.removeFirst(extra)
        for key in seen.keys { seen[key] = max(0, (seen[key] ?? 0) - extra) }
    }

    /// Its console (or its requests) since last asked, or all that's kept.
    func log(network: Bool, all: Bool) -> [Entry] {
        let from = all ? 0 : min(seen[network] ?? 0, entries.count)
        seen[network] = entries.count
        return entries[from...].filter { $0.level == "page" || ($0.level == "network") == network }
    }

    /// Errors nobody has been shown.
    var unseenErrors: Int { entries[min(seen[false] ?? 0, entries.count)...].count { $0.level == "error" } }

    // MARK: Finding

    private struct Place { var frame: String?; var found: BrowserScripts.Found; var point: CGPoint; var rect: CGRect }

    private func locate(_ target: BrowserCommand.Target, scrolls: Bool = true) async throws -> Place {
        ensureWindow()
        if case .point(let x, let y) = target {
            guard web.bounds.contains(CGPoint(x: x, y: y)) else {
                throw Problem("\(Int(x)), \(Int(y)) is outside the page's view (\(Int(web.bounds.width)) by \(Int(web.bounds.height))).")
            }
            return Place(found: BrowserScripts.Found(label: target.label), point: CGPoint(x: x, y: y), rect: CGRect(x: x - 12, y: y - 12, width: 24, height: 24))
        }
        var how = "name", text = "", places: [String?] = [nil] + childFrames
        switch target {
        case .ref(let n):
            guard let owner = refs.first(where: { $0.range.contains(n) }) else {
                throw Problem("There's no [\(n)] on the page now. Run `sandshell-browser read` again: the numbers change when the page does.")
            }
            (how, text, places) = ("ref", String(n), [owner.frame])
        case .css(let selector): (how, text) = ("css", selector)
        case .name(let name): text = name
        case .point: break
        }
        for frame in places {
            let found: BrowserScripts.Found
            do { found = try await run(BrowserScripts.Found.self, BrowserScripts.find, ["how": how, "target": text, "scrolls": scrolls], frame: frame) } catch {
                if frame == nil || places.count == 1 || dialog != nil { throw error }   // a frame that just left isn't the page's trouble
                continue
            }
            if found.missing == true { continue }
            if let error = found.error { throw Problem(error) }
            let at = try await offset(of: frame, CGPoint(x: found.x ?? 0, y: found.y ?? 0))
            let zoom = web.pageZoom
            return Place(frame: frame, found: found,
                         point: CGPoint(x: (at.x + (found.x ?? 0)) * zoom, y: (at.y + (found.y ?? 0)) * zoom),
                         rect: CGRect(x: (at.x + (found.left ?? 0)) * zoom, y: (at.y + (found.top ?? 0)) * zoom,
                                      width: (found.width ?? 0) * zoom, height: (found.height ?? 0) * zoom))
        }
        throw Problem(how == "ref" ? "[\(text)] is gone from the page. Run `sandshell-browser read` again."
            : "Nothing on the page is \(target.label). `sandshell-browser read` lists what's there.")
    }

    /// How far a frame's corner is from the page's.
    private func offset(of frame: String?, _ point: CGPoint) async throws -> CGPoint {
        var total = CGPoint.zero, child = frame
        for _ in 0..<8 {
            guard let id = child, id != topFrame else { return total }
            guard let parent = parents[id] else { throw Problem("That part of the page is gone. Run `sandshell-browser read` again.") }
            let by = try await run([Double].self, BrowserScripts.frameOffset,
                                   ["child": id, "x": point.x + total.x, "y": point.y + total.y], frame: parent)
            total.x += by[0]
            total.y += by[1]
            child = parent
        }
        return total
    }

    private func show(_ place: Place, by agent: String) async {
        pointer = Pointer(rect: place.rect.insetBy(dx: -4, dy: -4), label: agent)
        let shown = pointer
        // Long enough to see what's about to be touched, when someone could.
        try? await Task.sleep(for: .milliseconds(isOffscreen ? 20 : 350))
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            if self?.pointer == shown { self?.pointer = nil }
        }
    }

    // MARK: Acting

    private func mouse(_ type: NSEvent.EventType, _ point: CGPoint, clicks: Int = 1) {
        guard let window = web.window else { return }
        let location = web.convert(NSPoint(x: point.x, y: web.isFlipped ? point.y : web.bounds.height - point.y), to: nil)
        let down = type == .leftMouseDown || type == .leftMouseDragged || type == .rightMouseDown
        guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                             clickCount: type == .mouseMoved ? 0 : clicks, pressure: down ? 1 : 0) else { return }
        synthesize {
            switch type {
            case .mouseMoved: web.mouseMoved(with: event)
            case .leftMouseDown: web.mouseDown(with: event)
            case .leftMouseDragged: web.mouseDragged(with: event)
            case .leftMouseUp: web.mouseUp(with: event)
            case .rightMouseDown: web.rightMouseDown(with: event)
            case .rightMouseUp: web.rightMouseUp(with: event)
            default: break
            }
        }
    }

    private func synthesize(_ send: () -> Void) {
        web.isSynthesizing = true
        web.quietUntil = Date().addingTimeInterval(2)
        send()
        web.isSynthesizing = false
    }

    private func pause(_ milliseconds: Int = 30) async { try? await Task.sleep(for: .milliseconds(milliseconds)) }

    func click(_ target: BrowserCommand.Target, _ kind: BrowserCommand.Click, by agent: String) async throws -> String {
        let place = try await locate(target)
        let label = place.found.label ?? target.label
        // These open a menu or panel of the Mac's own, which would hold the app.
        if place.found.tag == "SELECT" { throw Problem("\(label) is a menu: choose with `sandshell-browser type <target> \"<choice>\"`.") }
        if let type = place.found.type, ["date", "time", "datetime-local", "month", "week", "color"].contains(type) {
            throw Problem("\(label) is a \(type) field: set it with `sandshell-browser type <target> <value>`.")
        }
        if place.found.type == "file" { throw Problem("\(label) takes files: use `sandshell-browser upload <target> <file>`.") }
        try await press(place, kind, by: agent)
        return "\(kind == .double ? "Double-clicked" : kind == .right ? "Right-clicked" : "Clicked") \(label)."
    }

    private func press(_ place: Place, _ kind: BrowserCommand.Click, by agent: String) async throws {
        if let over = place.found.covered { throw Problem("\(place.found.label ?? "That") is covered by \(over), so a click wouldn't reach it.") }
        await show(place, by: agent)
        mouse(.mouseMoved, place.point)
        await pause()
        if kind == .right {
            _ = try await run(Bool.self, BrowserScripts.holdMenu, frame: place.frame)
            mouse(.rightMouseDown, place.point)
            await pause()
            return mouse(.rightMouseUp, place.point)
        }
        for count in 1...(kind == .double ? 2 : 1) {
            mouse(.leftMouseDown, place.point, clicks: count)
            await pause()
            mouse(.leftMouseUp, place.point, clicks: count)
        }
    }

    func hover(_ target: BrowserCommand.Target, by agent: String) async throws -> String {
        let place = try await locate(target)
        await show(place, by: agent)
        mouse(.mouseMoved, CGPoint(x: place.point.x - 1, y: place.point.y))
        await pause()
        mouse(.mouseMoved, place.point)
        return "The pointer is over \(place.found.label ?? target.label)."
    }

    func drag(_ from: BrowserCommand.Target, _ to: BrowserCommand.Target, by agent: String) async throws -> String {
        // Each is scrolled to as it's found, so the first is looked up again
        // once the second has had its say: if that moves things, both won't fit.
        _ = try await locate(from)
        _ = try await locate(to)
        let start = try await locate(from)
        let finish = try await locate(to, scrolls: false)
        guard web.bounds.contains(start.point), web.bounds.contains(finish.point) else {
            throw Problem("Both ends have to be in view at once. Try `sandshell-browser size 1280 2000`, or drag by points.")
        }
        await show(start, by: agent)
        if start.found.draggable == true, start.frame == finish.frame {
            let corner = try await offset(of: start.frame, .zero), zoom = web.pageZoom
            let done = try await run(Bool.self, BrowserScripts.dragAndDrop, [
                "x1": start.point.x / zoom - corner.x, "y1": start.point.y / zoom - corner.y,
                "x2": finish.point.x / zoom - corner.x, "y2": finish.point.y / zoom - corner.y], frame: start.frame)
            if !done { throw Problem("There was nothing to drag there.") }
        } else if start.found.draggable == true {
            throw Problem("That can't be dragged between frames.")
        } else {
            mouse(.mouseMoved, start.point)
            mouse(.leftMouseDown, start.point)
            for step in 1...12 {
                await pause(16)
                let t = Double(step) / 12
                mouse(.leftMouseDragged, CGPoint(x: start.point.x + (finish.point.x - start.point.x) * t,
                                                 y: start.point.y + (finish.point.y - start.point.y) * t))
            }
            await pause()
            mouse(.leftMouseUp, finish.point)
        }
        return "Dragged \(start.found.label ?? from.label) to \(finish.found.label ?? to.label)."
    }

    func type(_ target: BrowserCommand.Target, _ text: String, add: Bool, enter: Bool, by agent: String) async throws -> String {
        if case .point = target { throw Problem("Type needs a field: a number from `sandshell-browser read`, its name, or css=<selector>.") }
        let place = try await locate(target)
        if place.found.secret == true {
            throw Problem("\(place.found.label ?? "That field") is for a password, code or card, which only the user types. Ask them to fill it in, in the browser beside this chat.")
        }
        let kind = place.found.type ?? ""
        let isField = place.found.editable == true || place.found.tag == "TEXTAREA"
            || (place.found.tag == "INPUT" && !["date", "time", "datetime-local", "month", "week", "color", "range"].contains(kind))
        if isField { try await press(place, .single, by: agent) } else { await show(place, by: agent) }
        await pause(60)
        let typed = try await run(BrowserScripts.Typed.self, BrowserScripts.type, ["text": text, "add": add], frame: place.frame)
        if let error = typed.error { throw Problem(error) }
        var said = typed.did ?? "Typed."
        if enter {
            _ = try await press(keys: ["Enter"])
            said += " Pressed Enter."
        }
        return said
    }

    func press(keys: [String]) async throws -> String {
        ensureWindow()
        let keys = keys.compactMap { name in BrowserKey(name).map { (name, $0) } }
        if keys.contains(where: \.1.usesClipboard) { throw Problem("Copy, cut and paste would use the user's own clipboard. Use `type`, `read` or `eval`.") }
        if keys.contains(where: \.1.types) {
            for frame in [nil] + childFrames where (try? await run(Bool.self, BrowserScripts.focusIsSecret, frame: frame)) == true {
                throw Problem("The cursor is in a password, code or card field, which only the user types in.")
            }
        }
        guard let window = web.window else { return "" }
        for (_, key) in keys {
            if key.modifiers == [.cmd], key.plain == "a" { web.selectAll(nil); continue }
            var flags: NSEvent.ModifierFlags = []
            for modifier in key.modifiers {
                switch modifier { case .shift: flags.insert(.shift); case .ctrl: flags.insert(.control); case .alt: flags.insert(.option); case .cmd: flags.insert(.command) }
            }
            if (key.plain.unicodeScalars.first?.value ?? 0) >= 0xF700 { flags.insert(.function) }
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                                   windowNumber: window.windowNumber, context: nil, characters: key.characters,
                                                   charactersIgnoringModifiers: key.characters, isARepeat: false, keyCode: key.code) else { continue }
                synthesize { type == .keyDown ? web.keyDown(with: event) : web.keyUp(with: event) }
            }
            await pause()
        }
        return "Pressed \(keys.map(\.0).joined(separator: " "))."
    }

    func scroll(_ how: BrowserCommand.Scroll) async throws -> String {
        ensureWindow()
        var arguments: [String: Any] = ["to": "", "dx": 0, "dy": 0, "pages": 0.0]
        switch how {
        case .to(let target): return "\(try await locate(target).found.label ?? target.label) is in view."
        case .by(let dx, let dy): (arguments["dx"], arguments["dy"]) = (dx, dy)
        case .pages(let pages): arguments["pages"] = pages
        case .top: arguments["to"] = "top"
        case .bottom: arguments["to"] = "bottom"
        }
        return try await run(String.self, BrowserScripts.scroll, arguments)
    }

    /// Click something that asks for files, and give it `files`.
    func upload(_ target: BrowserCommand.Target, _ files: [URL], by agent: String) async throws -> String {
        let place = try await locate(target)
        uploads = files
        defer { uploads = nil }
        try await press(place, .single, by: agent)
        for _ in 0..<40 where uploads != nil { await pause(50) }
        guard uploads == nil else { throw Problem("\(place.found.label ?? "That") didn't ask for a file.") }
        return "Gave \(place.found.label ?? target.label) \(files.map(\.lastPathComponent).joined(separator: ", "))."
    }

    func resize(_ width: Int, _ height: Int) throws -> String {
        ensureWindow()
        guard isOffscreen else { throw Problem("The browser is on the user's screen, which decides its size (\(Int(web.bounds.width)) by \(Int(web.bounds.height)) now).") }
        offscreen.setContentSize(NSSize(width: width, height: height))
        return "The browser is \(width) by \(height)."
    }

    // MARK: Dialogs

    /// Answer the page's dialog: nil cancels, anything else accepts (a
    /// prompt's text).
    @discardableResult
    func answerDialog(_ text: String?) -> Bool {
        guard let dialog else { return false }
        self.dialog = nil
        dialog.answer(text)
        return true
    }

    private func ask(_ dialog: Dialog) {
        answerDialog(nil)
        self.dialog = dialog
        finishWaiting(Problem(dialog.summary))
    }

    // MARK: Messages

    private final class Messages: NSObject, WKScriptMessageHandler {
        weak var page: BrowserPage?
        init(page: BrowserPage) { self.page = page }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let page, let body = message.body as? [String: Any] else { return }
            if message.name == "sandshellConsole" {
                guard let level = body["level"] as? String, let text = body["text"] as? String, level != "page" else { return }
                page.add(Entry(level: level, text: text))
            } else if let id = body["frame"] as? String {
                page.frames[id] = message.frameInfo
                if message.frameInfo.isMainFrame { page.topFrame = id }
            } else if let child = body["child"] as? String, let parent = body["parent"] as? String {
                page.parents[child] = parent
            }
        }
    }
}

// MARK: - Navigation

extension BrowserPage: WKNavigationDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url else { return .cancel }
        if action.shouldPerformDownload { return reach.allows(url) ? .download : .cancel }
        guard ["http", "https", "about", "blob", "data", "file"].contains(url.scheme?.lowercased() ?? "") else {
            // Another app's link: the one you just clicked opens, never one an agent or a page's script followed.
            if action.navigationType == .linkActivated, !isDriven(), web.touchedAt.map({ Date.now.timeIntervalSince($0) < 2 }) == true { NSWorkspace.shared.open(url) }
            return .cancel
        }
        guard action.targetFrame?.isMainFrame ?? true else {
            // (The rules decide what a frame loads too, but not what its name leads to.)
            guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return .allow }
            guard reach.allows(url) else { return .cancel }
            return await leadsInside(url) ? .cancel : .allow
        }
        guard reach.allows(url) else {
            if case .failure(let refusal) = reach.resolve(url) { failure = refusal.message } else { failure = "The browser can't go to \(BrowserAddress.display(url))." }
            return .cancel
        }
        if await leadsInside(url) {
            failure = BrowserReach.Refusal.privateNetwork(url.host() ?? "").message
            return .cancel
        }
        return .allow
    }

    /// Whether a public-looking name leads to this Mac's own network (a
    /// sandbox's browser isn't let in there).
    private func leadsInside(_ url: URL) async -> Bool {
        guard case .sandbox = reach, let host = url.host(), !url.isFileURL, !BrowserAddress.isPrivate(host: host) else { return false }
        return await BrowserAddress.resolvesToPrivate(host: host)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        let attached = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")?.lowercased().hasPrefix("attachment") == true
        return response.canShowMIMEType && !attached ? .allow : .download
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        failure = nil
        neededWidth = nil   // the next page's is its own
        applyZoom()
        refs = []
        // Its frames are the new page's: the old ones went with it.
        frames = frames.filter { $0.key == topFrame }
        parents = [:]
        add(Entry(level: "page", text: webView.url?.absoluteString ?? ""))
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { failed(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) { failed(error) }

    private func failed(_ error: any Error) {
        let error = error as NSError
        // Stopped, replaced by another page, or turned into a download.
        if error.code == NSURLErrorCancelled || (error.domain == "WebKitErrorDomain" && error.code == 102) { return }
        failure = error.localizedDescription
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finishWaiting(Problem("The page stopped working and is loading again."))
        webView.reload()
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { download.delegate = self }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { download.delegate = self }
}

// MARK: - What a page asks for

extension BrowserPage: WKUIDelegate {
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        onPopup?(configuration)?.web
    }

    func webViewDidClose(_ webView: WKWebView) { onClosed?() }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor @Sendable () -> Void) {
        ask(Dialog(kind: .alert, message: message) { _ in completionHandler() })
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor @Sendable (Bool) -> Void) {
        ask(Dialog(kind: .confirm, message: message) { completionHandler($0 != nil) })
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor @Sendable (String?) -> Void) {
        ask(Dialog(kind: .prompt, message: prompt, suggestion: defaultText ?? "") { completionHandler($0) })
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor @Sendable ([URL]?) -> Void) {
        if let files = uploads {
            uploads = nil
            return completionHandler(parameters.allowsMultipleSelection ? files : Array(files.prefix(1)))
        }
        guard !isDriven(), let window = webView.window, !isOffscreen else { return completionHandler(nil) }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.beginSheetModal(for: window) { completionHandler($0 == .OK ? panel.urls : nil) }
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo,
                 type: WKMediaCaptureType, decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void) {
        decisionHandler(.deny)
    }
}

extension BrowserPage: WKDownloadDelegate {
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
        let folder = URL.temporaryDirectory.appending(path: "sandshell-download-\(UUID().uuidString)", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = BrowserBridge.fileName(suggestedFilename)
        let file = folder.appending(path: name)
        downloads[ObjectIdentifier(download)] = (file, name)
        return file
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let done = downloads.removeValue(forKey: ObjectIdentifier(download)) else { return }
        onDownload?(done.file, done.name)
    }

    func download(_ download: WKDownload, didFailWithError error: any Error, resumeData: Data?) {
        let lost = downloads.removeValue(forKey: ObjectIdentifier(download))
        add(Entry(level: "error", text: "Download of \(lost?.name ?? "a file") failed: \(error.localizedDescription)"))
    }
}
