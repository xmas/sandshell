import AppKit
import Combine
import SwiftUI
import WebKit

/// A browser on the desk. Its page is one web view: in a window of its own
/// (full screen), its pane says so, and has it back when that closes.
final class BrowserApp: DeskApp {
    let browser: UUID
    private let hub: BrowserHub
    private var changes: AnyCancellable?

    init(_ browser: UUID, owner: UUID?, controller: WorkspaceController) {
        self.browser = browser
        hub = .hub(for: controller.rootURL)
        super.init(owner: owner, controller: controller)
        // Its page went somewhere, or is called something new.
        changes = controller.$browsers.dropFirst().sink { [weak self] _ in self?.onChange?() }
    }

    override var kind: String { "Browser" }
    override var symbol: String { "globe" }
    override var ref: CanvasRef { CanvasRef(browser: browser) }
    override var id: AnyHashable { browser }
    override var title: String { hub.record(browser)?.name ?? kind }
    override var folder: URL { hub.root }
    override var isInUse: Bool { owner.flatMap { controller?.browsers[$0] }?.first { $0.id == browser }?.isWorking == true }
    override var menuItems: [NSMenuItem] {
        [NSMenuItem("Close Browser") { [hub, browser] in hub.close(browser) }]
    }

    override func makeView() -> NSView {
        let view = NSHostingView(rootView: BrowserPane(hub: hub, id: browser, isWindow: isInWindow))
        view.sizingOptions = []
        return view
    }
    override func appear() { if isInWindow { hub.setInWindow(browser, true) } }
    override func disappear() {
        guard isInWindow else { return }   // (a pane's holder lets its page go on, off screen)
        hub.setInWindow(browser, false)
        if let page = hub.existing(browser), page.web.isDescendant(of: view) { page.goOffscreen() }
    }
    override func another() -> DeskApp {
        guard let controller else { return self }
        return BrowserApp(browser, owner: owner, controller: controller)
    }
}

/// One of a chat's browsers: its page, loaded where it was left.
struct BrowserPane: View {
    let hub: BrowserHub
    let id: UUID
    var isWindow = false
    @State private var page: BrowserPage?

    var body: some View {
        Group {
            if let page { BrowserView(hub: hub, page: page, isWindow: isWindow) } else { Color.clear }
        }
        .task(id: id) { page = try? await hub.page(id) }
    }
}

/// A browser as a pane shows it: its address bar, who's using it,
/// what's being asked, and the page.
struct BrowserView: View {
    @ObservedObject var hub: BrowserHub
    @ObservedObject var page: BrowserPage
    /// In the browser's own window, and not its pane.
    var isWindow = false
    @State private var address = ""
    @State private var reply = ""
    @FocusState private var editsAddress: Bool

    var body: some View {
        if hub.inWindow.contains(page.id) == isWindow { browser } else if isWindow { Color.clear } else { elsewhere }
    }

    /// Its pane, while it's in a window of its own.
    private var elsewhere: some View {
        VStack(spacing: 12) {
            Text("This browser is in a window of its own").foregroundStyle(.secondary)
            HStack {
                Button("Show Window") { AppWindowController.window(of: page.id)?.bringForward() }
                Button("Bring It Back") { AppWindowController.window(of: page.id)?.close() }
            }
        }
        .font(.role(.body))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var browser: some View {
        VStack(spacing: 0) {
            bar
            Divider()
            if let driver = hub.drivers[page.id] {
                // (Who it is, the card's title bar says.)
                strip(.orange, driver.step, "") {
                    Button("Take Over") { hub.takeOver(page.id) }
                        .help("\(driver.agent) stops clicking and typing here. The page stays as it is.")
                }
            } else if let agent = hub.tookOver[page.id] {
                strip(.secondary, "You took over this browser", "\(agent) won’t click or type here until you give it back.") {
                    Button("Give Back") { hub.giveBack(page.id) }
                }
            }
            if let dialog = page.dialog { dialogStrip(dialog) }
            if let failure = page.failure { strip(.orange, "This page didn’t load", failure) { Button("Try Again") { page.reload() } } }
            ZStack {
                WebContainer(page: page)
                if let pointer = page.pointer { PointerMark(pointer: pointer) }
                if hub.question?.browser == page.id, let question = hub.question { permission(question) }
            }
        }
        .onAppear {
            showAddress()
            if address.isEmpty, hub.drivers[page.id] == nil { editsAddress = true }
        }
        .onChange(of: page.url) { if !editsAddress { showAddress() } }
        .onChange(of: editsAddress) { if !editsAddress { showAddress() } }
        .onChange(of: page.dialog?.message) { reply = page.dialog?.suggestion ?? "" }
    }

    private func showAddress() {
        let shown = page.url?.absoluteString ?? ""
        address = shown == "about:blank" ? "" : shown
    }

    private var bar: some View {
        HStack(spacing: 6) {
            Button("Back", systemImage: "chevron.left") { hub.takeOver(page.id); page.back() }.disabled(!page.canGoBack)
            Button("Forward", systemImage: "chevron.right") { hub.takeOver(page.id); page.forward() }.disabled(!page.canGoForward)
            if page.isLoading { Button("Stop", systemImage: "xmark") { page.stop() } } else {
                Button("Reload", systemImage: "arrow.clockwise") { page.reload() }
            }
            TextField("Address or search", text: $address)
                .textFieldStyle(.roundedBorder)
                .font(.role(.body))
                .focused($editsAddress)
                .onSubmit {
                    let typed = address
                    editsAddress = false
                    Task { await hub.go(typed, in: page.id) }
                }
                .accessibilityIdentifier("browser-address")
            if abs(page.scale - 1) > 0.005 {
                Button(Double(page.scale).formatted(.percent.precision(.fractionLength(0)))) { page.zoom(.actual) }
                    .labelStyle(.titleOnly)
                    .monospacedDigit()
                    .help(page.zoom == .automatic ? "Drawn smaller, to fit. Click for its actual size." : "Click for its actual size.")
                    .accessibilityIdentifier("browser-zoom")
            }
            Menu("Browser Options", systemImage: "ellipsis") {
                Button("Zoom In") { page.zoom(.bigger) }
                Button("Zoom Out") { page.zoom(.smaller) }
                Button("Actual Size") { page.zoom(.actual) }.disabled(abs(page.scale - 1) < 0.005)
                Button("Zoom to Fit") { page.zoom(.fit) }
                Divider()
                Button("Open in Default Browser") { if let url = page.url { NSWorkspace.shared.open(url) } }.disabled(page.url?.isFileURL ?? true)
                Button("Copy Address") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(page.url?.absoluteString ?? "", forType: .string)
                }.disabled(page.url == nil)
                Divider()
                Toggle("Agents in This Folder Can Use Its Browsers", isOn: Binding { hub.profile.agentsAllowed } set: { hub.setAgentsAllowed($0) })
                Divider()
                Button("Close Browser") { hub.close(page.id) }
            }
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .menuStyle(.borderlessButton)
        .padding(.horizontal, 10)
        .frame(height: 36)
    }

    private func strip(_ color: Color, _ title: String, _ detail: String, @ViewBuilder buttons: () -> some View) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Circle().fill(color).frame(width: 7, height: 7).accessibilityHidden(true)
                Text(title).font(.role(.bodyEmphasis)).layoutPriority(1)
                Text(detail).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail).help(detail)
                Spacer(minLength: 8)
                buttons().controlSize(.small)
            }
            .font(.role(.body))
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background(color.opacity(0.10))
            Divider()
        }
    }

    private func dialogStrip(_ dialog: BrowserPage.Dialog) -> some View {
        strip(.orange, "The page asks", dialog.message) {
            if dialog.kind == .prompt { TextField("Answer", text: $reply).frame(width: 160) }
            if dialog.kind != .alert { Button("Cancel") { page.answerDialog(nil) } }
            Button("OK") { page.answerDialog(reply) }
        }
    }

    private func permission(_ question: BrowserHub.Question) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Let agents use browsers in “\(hub.root.lastPathComponent)”?").font(.role(.title))
            Text("\(question.agent) wants to open a page. Agents here could go to any website, click, type, run scripts, download into this folder, and open their sandbox’s servers. They act as you on sites you sign in to in this browser, and a page can hold text written to steer them.")
                .fixedSize(horizontal: false, vertical: true)
            Text("It has its own cookies, not your everyday browser’s, and can’t reach this Mac’s other servers or your network. You can watch, and take over at any time.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Not Now") { hub.answer(false) }.keyboardShortcut(.cancelAction)
                Button("Allow Full Control") { hub.answer(true) }.buttonStyle(.borderedProminent)
            }
        }
        .font(.role(.body))
        .padding(16)
        .frame(width: 420)
        .background(.background, in: .rect(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator))
        .shadow(color: .black.opacity(0.2), radius: 18, y: 6)
    }
}

/// Where an agent is about to click or type, and which agent.
private struct PointerMark: View {
    let pointer: BrowserPage.Pointer

    var body: some View {
        GeometryReader { _ in
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(.orange, lineWidth: 2)
                .frame(width: pointer.rect.width, height: pointer.rect.height)
                .overlay(alignment: pointer.rect.minY > 26 ? .topLeading : .bottomLeading) {
                    Text(pointer.label)
                        .font(.role(.meta))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .background(.orange, in: .rect(cornerRadius: 4))
                        .fixedSize()
                        .offset(y: pointer.rect.minY > 26 ? -20 : 20)
                }
                .offset(x: pointer.rect.minX, y: pointer.rect.minY)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Holds the page's web view while it's on screen; it goes on working off
/// screen when this goes.
struct WebContainer: NSViewRepresentable {
    let page: BrowserPage

    final class Holder: NSView {
        var page: BrowserPage?
        private var shown: AnyCancellable?

        /// The window's tab is in front again: the page, if an agent used it
        /// off screen meanwhile, comes back.
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            shown = window.map { window in
                NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification, object: window)
                    .merge(with: NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification, object: window))
                    .sink { [weak self] _ in MainActor.assumeIsolated { self?.takeBack() } }
            }
        }
        func takeBack() {
            guard let page, let window, !window.isBehindAnotherTab else { return }
            hold(page)
        }

        func hold(_ page: BrowserPage) {
            guard self.page !== page || page.web.superview !== self else { return }
            release()
            self.page = page
            page.web.removeFromSuperview()
            page.web.autoresizingMask = []
            page.web.frame = bounds
            addSubview(page.web)
            page.cameOnscreen()
        }
        /// (By hand: made at no size, a resizing mask has nothing to go by.)
        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            if let page, page.web.superview === self { page.web.frame = bounds }
        }
        func release() {
            if let page, page.web.superview === self { page.goOffscreen() }
            page = nil
        }
    }

    func makeNSView(context: Context) -> Holder {
        let holder = Holder()
        holder.hold(page)
        return holder
    }
    func updateNSView(_ holder: Holder, context: Context) {
        // (Behind another tab, it may be off screen for its agent.)
        if holder.page === page, holder.window?.isBehindAnotherTab == true { return }
        holder.hold(page)
    }
    static func dismantleNSView(_ holder: Holder, coordinator: ()) { holder.release() }
}
