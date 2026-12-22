import AppKit

/// What the menu bar status shows: the sessions that need you, are working
/// or finished while you were elsewhere, across every open window.
struct StatusMenuModel: Equatable {
    struct Entry: Equatable {
        let id: UUID
        let workspace: String
        let name: String
        let status: SessionRowStatus
    }

    var entries: [Entry]
    /// Network requests waiting in any sandbox (`NetworkRequests`).
    var networkWaiting: Int

    /// The states worth a line in the menu.
    static func lists(_ state: SessionRowStatus.State) -> Bool {
        [.needsYou, .working, .finishedUnread].contains(state)
    }

    init(entries: [Entry], networkWaiting: Int = 0) {
        self.networkWaiting = networkWaiting
        // Whatever needs you first, then what's working, then what finished.
        let order: [SessionRowStatus.State] = [.needsYou, .working, .finishedUnread]
        self.entries = entries.filter { Self.lists($0.status.state) }
            .enumerated()
            .sorted { a, b in
                let ra = order.firstIndex(of: a.element.status.state) ?? 9
                let rb = order.firstIndex(of: b.element.status.state) ?? 9
                return ra != rb ? ra < rb : a.offset < b.offset
            }
            .map(\.element)
    }

    var needsYou: Int { entries.count { $0.status.state == .needsYou } }
    var working: Int { entries.count { $0.status.state == .working } }
    var finished: Int { entries.count { $0.status.state == .finishedUnread } }

    /// The menu bar symbol: what's most pressing.
    var symbol: String {
        if needsYou > 0 { return "exclamationmark.bubble.fill" }
        if networkWaiting > 0 { return "exclamationmark.shield.fill" }
        if working > 0 { return "shippingbox.fill" }
        return "shippingbox"
    }

    /// Beside the symbol: how many need you (a network request does too),
    /// else how many work (nothing when idle).
    var title: String {
        if needsYou + networkWaiting > 0 { return "\(needsYou + networkWaiting)" }
        if working > 0 { return "\(working)" }
        return ""
    }

    /// The menu's first line.
    var headline: String {
        var parts: [String] = []
        if needsYou > 0 { parts.append("\(needsYou) need\(needsYou == 1 ? "s" : "") you") }
        if networkWaiting > 0 { parts.append("\(networkWaiting) network request\(networkWaiting == 1 ? "" : "s")") }
        if working > 0 { parts.append("\(working) working") }
        if finished > 0 { parts.append("\(finished) finished") }
        return parts.isEmpty ? "No agents working" : parts.joined(separator: " · ")
    }

    /// A session's line: "Name — Working · 3/6" (the workspace when there's
    /// more than one).
    func line(_ entry: Entry, showWorkspace: Bool) -> String {
        let status = [entry.status.word, entry.status.detail].compactMap { $0 }.joined(separator: " · ")
        let name = showWorkspace ? "\(entry.workspace) › \(entry.name)" : entry.name
        return "\(name) — \(status)"
    }
}

/// Sandshell in the menu bar: what's working and what needs you, in every
/// window, a session a click away; whether the Mac's kept awake.
@MainActor
final class StatusMenuController: NSObject, NSMenuDelegate {
    static let shared = StatusMenuController()
    static let key = "showsMenuBarStatus"

    static var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: key)
            shared.refresh()
        }
    }

    private var item: NSStatusItem?
    private var timer: Timer?
    private var shown: StatusMenuModel?
    private var windows: () -> [MainWindowController] = { [] }
    private var onSelect: (UUID) -> Void = { _ in }

    func start(windows: @escaping () -> [MainWindowController], onSelect: @escaping (UUID) -> Void) {
        self.windows = windows
        self.onSelect = onSelect
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
            MainActor.assumeIsolated { StatusMenuController.shared.refresh() }
        }
        timer?.tolerance = 0.4
        refresh()
    }

    /// Every open window's sessions, each once (two windows can share a folder).
    func model() -> StatusMenuModel {
        var seen = Set<UUID>()
        var entries: [StatusMenuModel.Entry] = []
        for window in windows() {
            guard let controller = window.workspaceController else { continue }
            for session in controller.orderedSessions where seen.insert(session.id).inserted {
                entries.append(.init(id: session.id, workspace: window.root.lastPathComponent,
                                     name: controller.displayName(of: session),
                                     status: .of(controller.runtime(session.id), agent: session.agent)))
            }
        }
        return StatusMenuModel(entries: entries, networkWaiting: NetworkRequests.shared.pending.count)
    }

    func refresh() {
        guard Self.isEnabled else {
            if let item { NSStatusBar.system.removeStatusItem(item) }
            item = nil
            shown = nil
            return
        }
        let now = model()
        if item == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            let menu = NSMenu()
            menu.delegate = self
            item.menu = menu
            item.button?.imagePosition = .imageLeading
            self.item = item
        } else if now == shown {
            return
        }
        shown = now
        guard let button = item?.button else { return }
        button.image = NSImage(systemSymbolName: now.symbol, accessibilityDescription: "Sandshell")
        button.image?.isTemplate = true
        button.title = now.title
        button.toolTip = "Sandshell — \(now.headline)"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        let model = model()
        menu.removeAllItems()
        let headline = NSMenuItem(title: model.headline, action: nil, keyEquivalent: "")
        headline.isEnabled = false
        menu.addItem(headline)
        let workspaces = Set(model.entries.map(\.workspace))
        for entry in model.entries {
            let item = NSMenuItem(model.line(entry, showWorkspace: workspaces.count > 1)) { [weak self] in
                NSApp.activate()
                self?.onSelect(entry.id)
            }
            item.image = NSImage(systemSymbolName: Self.symbol(entry.status.state), accessibilityDescription: nil)
            menu.addItem(item)
        }
        addNetworkRequests(to: menu)
        menu.addItem(.separator())
        let awake = NSMenuItem("Keep Mac Awake While Agents Work") { KeepAwake.isEnabled.toggle() }
        awake.state = KeepAwake.isEnabled ? .on : .off
        menu.addItem(awake)
        if let reason = KeepAwake.shared.reason {
            let why = NSMenuItem(title: "Kept awake: \(reason)", action: nil, keyEquivalent: "")
            why.isEnabled = false
            menu.addItem(why)
        }
        menu.addItem(.separator())
        // Start from here, whatever's in front.
        menu.addItem(NSMenuItem("New Chat") { (NSApp.delegate as? AppDelegate)?.newChat(draft: "", urls: [], send: false) })
        menu.addItem(NSMenuItem("Open…") { NSApp.activate(); (NSApp.delegate as? AppDelegate)?.showOpenPalette() })
        menu.addItem(NSMenuItem("Open Sandshell") {
            NSApp.activate()
            NSApp.windows.first { $0.isVisible && $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
        })
        menu.addItem(NSMenuItem("Hide This From the Menu Bar") { StatusMenuController.isEnabled = false })
    }

    /// Each sandbox's waiting network request, its answers in a submenu, and
    /// the Network Requests window.
    private func addNetworkRequests(to menu: NSMenu) {
        let requests = NetworkRequests.shared
        menu.addItem(.separator())
        if !requests.pending.isEmpty {
            menu.addItem(.sectionHeader(title: "Network · \(requests.pending.count) Waiting"))
            for request in requests.pending.prefix(8) {
                func answer(_ title: String, _ answer: NetworkAnswer) -> NSMenuItem {
                    NSMenuItem(title) { requests.answerAndTell(request, answer) }
                }
                var answers = [NSMenuItem]()
                if request.offers("allow") { answers.append(answer("Allow in “\(request.sandbox)”", .allow)) }
                answers.append(answer("Allow Everywhere", .allowEverywhere))
                if request.offers("dismiss") { answers.append(answer("Don’t Allow", .dismiss)) }
                answers.append(answer("Block Everywhere", .blockEverywhere))
                let item = NSMenuItem("\(request.host) — \(request.sandbox)", symbol: "network", submenu: answers)
                item.toolTip = request.summary.isEmpty ? request.target : request.summary
                menu.addItem(item)
            }
        }
        let window = NSMenuItem(requests.pending.count > 8 ? "All Network Requests…" : "Network Requests…") {
            NSApp.activate()
            NetworkRequestsWindowController.shared.show()
        }
        window.image = NSImage(systemSymbolName: "network.badge.shield.half.filled", accessibilityDescription: nil)
        menu.addItem(window)
    }

    private static func symbol(_ state: SessionRowStatus.State) -> String {
        switch state {
        case .needsYou: "exclamationmark.circle.fill"
        case .working: "circle.dotted"
        default: "checkmark.circle"
        }
    }
}
