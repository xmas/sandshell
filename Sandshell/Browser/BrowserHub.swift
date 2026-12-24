import AppKit
import Combine
import WebKit

/// A folder's browsers, whichever of its windows shows them: their pages,
/// whether agents may use them, who's using each, and the commands agents
/// leave (`BrowserBridge`).
@MainActor
final class BrowserHub: ObservableObject {
    /// An agent using a browser.
    struct Driver: Equatable { var agent: String; var step: String; var at: Date }
    /// "May agents in this folder use its browsers?", up in `browser`.
    struct Question: Equatable { var agent: String; var browser: UUID }

    /// How long a browser stays an agent's after its last step.
    static let lease: TimeInterval = 12
    /// How long a question waits before the agent is told to carry on.
    static let patience: TimeInterval = 120

    let root: URL
    @Published private(set) var profile: BrowserProfile { didSet { publish() } }
    @Published private(set) var drivers: [UUID: Driver] = [:] { didSet { publish() } }
    /// Browsers you took back, and from which agent.
    @Published private(set) var tookOver: [UUID: String] = [:]
    /// Browsers in a window of their own (`AppWindowController`), not in their panes.
    @Published private(set) var inWindow: Set<UUID> = []
    @Published private(set) var question: Question? { didSet { publish() } }

    /// Put a browser in view, beside its chat.
    var show: (BrowserRecord) -> Void = { _ in }
    /// Which sandbox a session's commands come from.
    var sandbox: (UUID?) -> String? = { _ in nil }
    var agentName: (UUID?) -> String = { _ in "Agent" }
    /// The session a process says it's for, as the sidebar knows it.
    var sessionNamed: (UUID) -> UUID? = { $0 }
    /// Someone should know a question is waiting.
    var announce: (UUID?, String) -> Void = { _, _ in }
    /// A sandbox's ports as published on this Mac, publishing `port` too if asked.
    var ports: (String, Int?) async -> [Int: Int] = BrowserHub.publishedPorts

    private let bridge: BrowserBridge
    private let storage: URL
    private var pages: [UUID: BrowserPage] = [:]
    /// Which browser a page opened each from: it's back when that closes itself.
    private var openers: [UUID: UUID] = [:]
    private var answers: [CheckedContinuation<Bool, Never>] = []
    private var leases: [UUID: Task<Void, Never>] = [:]
    private var queues: [UUID?: Task<Void, Never>] = [:]
    private var polling: Task<Void, Never>?
    private var saving: Task<Void, Never>?
    private lazy var dataStore = WKWebsiteDataStore(forIdentifier: profile.dataStore)

    init(root: URL, storage: URL = BrowserProfile.directory, bridge: BrowserBridge? = nil) {
        self.root = root
        self.storage = storage
        self.bridge = bridge ?? BrowserBridge(root: root)
        profile = BrowserProfile.load(root: root, in: storage)
    }

    // MARK: One per folder

    private static var hubs: [String: BrowserHub] = [:]
    private final class Weak {
        weak var controller: WorkspaceController?
        var changes: AnyCancellable?
        init(_ c: WorkspaceController) { controller = c }
    }
    private var controllers: [Weak] = []

    static func hub(for root: URL) -> BrowserHub {
        let key = root.realPath
        if let hub = hubs[key] { return hub }
        let hub = BrowserHub(root: root)
        hubs[key] = hub
        return hub
    }

    /// A window opened on the folder: its browsers' commands are read while
    /// there's one.
    static func attach(_ controller: WorkspaceController) {
        guard !AppDelegate.isHostingTests else { return }
        let hub = hub(for: controller.workspace.rootURL)
        hub.controllers.removeAll { $0.controller == nil || $0.controller === controller }
        let window = Weak(controller)
        hub.controllers.append(window)
        hub.connect()
        // Ones whose chat was deleted while nothing showed the folder.
        hub.profile.browsers.removeAll { hub.session($0.session) == nil }
        hub.publish()
        window.changes = controller.$revision.dropFirst().sink { [weak hub] _ in hub?.putAwayOrphans() }
        hub.startPolling()
    }

    static func detach(_ controller: WorkspaceController) {
        guard let hub = hubs[controller.workspace.rootURL.realPath] else { return }
        hub.controllers.removeAll { $0.controller == nil || $0.controller === controller }
        guard hub.controllers.isEmpty else { return }
        hub.stop()
        hubs[controller.workspace.rootURL.realPath] = nil
    }

    /// Every window's chats list their browsers.
    private func publish() {
        guard !controllers.isEmpty else { return }
        var lists: [UUID: [BrowserSummary]] = [:]
        for session in Set(profile.browsers.compactMap(\.session)) {
            lists[session] = named(of: session).map { record, name in
                BrowserSummary(id: record.id, title: name, address: record.url.map(BrowserAddress.site) ?? "", usedAt: record.usedAt,
                               isWorking: drivers[record.id] != nil, isAsking: question?.browser == record.id)
            }
        }
        for window in controllers { window.controller?.setBrowsers(lists) }
    }

    /// A deleted chat's pages stop; they're forgotten when the folder next opens.
    private func putAwayOrphans() {
        for record in profile.browsers where pages[record.id] != nil && session(record.session) == nil {
            release(record.id)
            end(record.id)
        }
    }

    func setInWindow(_ id: UUID, _ isIn: Bool) {
        if isIn { inWindow.insert(id) } else { inWindow.remove(id) }
    }

    /// A browser's page is over, and any window of its own.
    private func end(_ id: UUID) {
        AppWindowController.window(of: id)?.close()
        pages.removeValue(forKey: id)?.close()
    }

    private func connect() {
        sessionNamed = { [weak self] process in
            let open = self?.controllers.compactMap(\.controller) ?? []
            if self?.session(process) != nil { return process }
            return open.lazy.compactMap { $0.sessionForProcess(process) }.first
        }
        sandbox = { [weak self] id in
            guard let (controller, session) = self?.session(id), controller.place(of: session).runner == .sandbox else { return nil }
            return controller.containerName(for: session.containerAgentKind)
        }
        agentName = { [weak self] id in
            self?.session(id)?.session.agent.displayName ?? "Agent"
        }
        announce = { [weak self] id, text in
            guard let id, let (controller, session) = self?.session(id) else { return }
            NotificationManager.shared.sendNeedsInput(sessionID: id, agentName: session.agent.displayName,
                                                      sessionName: controller.displayName(of: session), text: text)
        }
        show = { [weak self] record in
            guard let (controller, session) = self?.session(record.session) else { return }
            controller.showBrowser(record.id, in: session.id)
        }
    }

    /// A session of the folder's, in any of its windows, and that window's controller.
    private func session(_ id: UUID?) -> (controller: WorkspaceController, session: Session)? {
        guard let id else { return nil }
        for case let controller? in controllers.map(\.controller) {
            if let session = controller.session(id: id) { return (controller, session) }
        }
        return nil
    }

    private func startPolling() {
        guard polling == nil else { return }
        Task.detached(priority: .background) { [bridge] in bridge.sweep() }
        polling = Task { [weak self, bridge] in
            var looked: Date?, busy = Date.distantPast
            while !Task.isCancelled {
                // The folder moves with each command and each answer.
                if let modified = bridge.modified, modified != looked || Date() < busy {
                    looked = modified
                    let waiting = bridge.take()
                    if !waiting.isEmpty { busy = Date().addingTimeInterval(5) }
                    for request in waiting { self?.receive(request) }
                }
                // (With no browser up, the first command can wait a moment.)
                let idle = self?.pages.isEmpty != false ? 1000 : 250
                try? await Task.sleep(for: .milliseconds(Date() < busy ? 60 : idle))
            }
        }
    }

    /// No window is left on the folder.
    func stop() {
        polling?.cancel()
        polling = nil
        queues.values.forEach { $0.cancel() }
        answer(false)
        save()
        inWindow.forEach(end)
        pages.values.forEach { $0.close() }
        pages = [:]
    }

    // MARK: Browsers

    /// A chat's browsers, oldest first (nil: ones from no known chat).
    func browsers(of session: UUID?) -> [BrowserRecord] { profile.browsers.filter { $0.session == session } }
    func record(_ id: UUID) -> BrowserRecord? { profile.browsers.first { $0.id == id } }
    /// Those, each with a name no other of the chat's has.
    private func named(of session: UUID?) -> [(record: BrowserRecord, name: String)] {
        let mine = browsers(of: session)
        return Array(zip(mine, mine.map(\.name).numbered))
    }

    /// A browser's page, loaded where it was left if this is the first look.
    func page(_ id: UUID) async throws -> BrowserPage {
        guard let record = record(id) else { throw Self.closed }
        if let page = pages[id], page.isLimited { return page }
        // One opening, whoever asks meanwhile.
        if let opening = openings[id] { return try await opening.value }
        let opening = Task { try await opened(record) }
        openings[id] = opening
        defer { openings[id] = nil }
        return try await opening.value
    }
    private var openings: [UUID: Task<BrowserPage, any Error>] = [:]
    private static let closed = BrowserPage.Problem("That browser was closed.")

    /// Never handed out before its limits are on: a blank page's scripts could
    /// reach this Mac's network.
    private func opened(_ record: BrowserRecord) async throws -> BrowserPage {
        let isNew = pages[record.id] == nil, page = pages[record.id] ?? make(record.id)
        do { try await page.setReach(reach(for: record.session)) } catch {
            if isNew { pages.removeValue(forKey: record.id)?.close() }
            throw error
        }
        guard pages[record.id] === page else { throw Self.closed }   // closed meanwhile
        if page.url == nil, let url = record.url { try? page.load(url) }
        return page
    }

    /// A new one of a chat's, after its others.
    private func add(to session: UUID?) -> BrowserRecord {
        let taken = browsers(of: session).map { $0.number ?? 1 }
        let record = BrowserRecord(session: session, number: (1...).first { !taken.contains($0) })
        profile.browsers.append(record)
        return record
    }

    /// A browser you open yourself beside a chat: empty, its address bar ready.
    func newBrowser(for session: UUID) -> UUID? {
        guard self.session(session) != nil else { return nil }
        let record = add(to: session)
        save()
        return record.id
    }

    /// Its page, if it has one.
    func existing(_ id: UUID) -> BrowserPage? { pages[id] }

    private func make(_ id: UUID, configuration: WKWebViewConfiguration? = nil) -> BrowserPage {
        let page = BrowserPage(id: id, reach: .sandbox(root: root, ports: [:]), dataStore: dataStore, configuration: configuration)
        pages[id] = page
        page.isDriven = { [weak self] in self?.drivers[id] != nil }
        page.onTouched = { [weak self] in self?.takeOver(id) }
        page.onClosed = { [weak self] in
            guard let self else { return }
            let opener = self.openers[id].flatMap(self.record)
            self.close(id)
            if let opener { self.show(opener) }   // a sign-in window, say: back to the page that asked
        }
        page.onMoved = { [weak self, weak page] in
            guard let self, let page else { return }
            self.change(id) { record in
                if let url = page.url, url.absoluteString != "about:blank" { record.url = url }
                record.title = page.title
            }
        }
        page.onPopup = { [weak self, weak page] configuration in
            guard let self, let page, let session = self.record(id).map(\.session) else { return nil }
            let record = self.add(to: session)
            self.openers[record.id] = id
            let popup = self.make(record.id, configuration: configuration)
            popup.use(page.reach, rules: page.rules)
            popup.goOffscreen()
            if let driver = self.drivers[id] { self.drive(record.id, driver.agent, driver.step) }
            self.show(record)
            return popup
        }
        page.onDownload = { [weak self] file, name in self?.downloaded(file, name, in: id) }
        return page
    }

    private func change(_ id: UUID, _ edit: (inout BrowserRecord) -> Void) {
        guard let index = profile.browsers.firstIndex(where: { $0.id == id }) else { return }
        var record = profile.browsers[index]
        edit(&record)
        guard record != profile.browsers[index] else { return }
        profile.browsers[index] = record
        saving?.cancel()
        saving = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { self?.save() }
        }
    }

    private func save() {
        saving?.cancel()
        do { try profile.save(in: storage) } catch { Log.error(.workspace, "couldn't save the browsers of \(root.lastPathComponent): \(error)") }
    }

    func close(_ id: UUID) {
        if question?.browser == id { answer(false) }
        release(id)
        tookOver[id] = nil
        openers[id] = nil
        news[id] = nil
        saves[id] = nil
        end(id)
        profile.browsers.removeAll { $0.id == id }
        save()
    }

    private func downloaded(_ file: URL, _ name: String, in id: UUID) {
        let before = saves[id]
        saves[id] = Task { [weak self, bridge] in
            await before?.value
            let said = await Task.detached { Self.save(file, named: name, with: bridge) }.value
            if self?.record(id) != nil { self?.news[id, default: []].append(said) }
        }
    }
    /// Downloads on their way into the folder.
    private var saves: [UUID: Task<Void, Never>] = [:]

    nonisolated private static func save(_ file: URL, named name: String, with bridge: BrowserBridge) -> String {
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        do {
            guard try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0 <= BrowserBridge.uploadLimit else {
                return "\(name) is too big to keep, so it wasn't."
            }
            let data = try Data(contentsOf: file, options: .mappedIfSafe)
            let stamp = UUID().uuidString.prefix(4).lowercased()
            let saved = try bridge.write(data, named: "\(stamp)-\(name)", in: "downloads")
            return "Downloaded \(name) to {{dir}}/\(saved)."
        } catch { return "Downloading \(name) failed: \(error.localizedDescription)" }
    }

    /// What happened in a browser that its agent hasn't been told.
    private var news: [UUID: [String]] = [:]

    // MARK: Reach

    private func reach(for session: UUID?, publishing port: Int? = nil) async -> BrowserReach {
        guard let name = sandbox(session) else { return .sandbox(root: root, ports: [:]) }
        return .sandbox(root: root, ports: await ports(name, port))
    }

    private static func publishedPorts(of name: String, publishing port: Int?) async -> [Int: Int] {
        func now() async -> [Int: Int] {
            let sandbox = (try? await SbxClient.shared.list(within: 3))?.first { $0.name == name }
            return Dictionary((sandbox?.distinctPorts ?? []).filter { $0.proto.lowercased() != "udp" }.map { ($0.sandboxPort, $0.hostPort) },
                              uniquingKeysWith: { first, _ in first })
        }
        let ports = await now()
        guard let port, ports[port] == nil else { return ports }
        do { try await SbxClient.shared.publishPort(port, of: name) } catch {
            Log.error(.sbx, "browser: couldn't publish port \(port) of \(name): \(error.localizedDescription)")
            return ports
        }
        return await now()
    }

    /// Load `address` in a browser, publishing the sandbox's port if it needs one.
    private func load(_ address: URL, in page: BrowserPage, for session: UUID?) async throws {
        var reach = await reach(for: session)
        if case .failure(.unpublished(let port)) = reach.resolve(address) { reach = await self.reach(for: session, publishing: port) }
        try await page.setReach(reach)
        try page.load(address)
    }

    /// The address typed in the browser's own field.
    func go(_ typed: String, in id: UUID) async {
        guard let url = BrowserAddress.url(from: typed), let record = record(id) else { return }
        takeOver(id)
        do { try await load(url, in: page(id), for: record.session) } catch { Alerts.inform("Can’t Open That Page", error.localizedDescription, in: pages[id]?.web.window) }
    }

    // MARK: Who's using it

    private func drive(_ id: UUID, _ agent: String, _ step: String) {
        drivers[id] = Driver(agent: agent, step: step, at: .now)
        leases[id]?.cancel()
        leases[id] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.lease))
            if !Task.isCancelled { self?.release(id) }
        }
    }

    private func release(_ id: UUID) {
        leases.removeValue(forKey: id)?.cancel()
        drivers[id] = nil
    }

    /// You take a browser back from an agent using it.
    func takeOver(_ id: UUID) {
        guard let driver = drivers[id] else { return }
        tookOver[id] = driver.agent
        release(id)
    }

    func giveBack(_ id: UUID) { tookOver[id] = nil }

    // MARK: Permission

    /// Whether agents in this folder may use its browsers.
    func setAgentsAllowed(_ allowed: Bool) {
        guard profile.agentsAllowed != allowed else { return }
        profile.agentsAllowed = allowed
        save()
    }

    func answer(_ allowed: Bool) {
        if allowed { setAgentsAllowed(true) }
        question = nil
        let waiting = answers
        answers = []
        waiting.forEach { $0.resume(returning: allowed) }
    }

    private func permit(_ session: UUID?, in browser: UUID) async throws {
        if profile.agentsAllowed || AutomatedRun.isActive { return }
        let agent = agentName(session)
        if question == nil {
            let asked = Question(agent: agent, browser: browser)
            question = asked
            if let record = record(browser) { show(record) }
            announce(session, "Wants to use a browser. Answer in the browser.")
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.patience))
                if self?.question == asked { self?.answer(false) }
            }
        }
        guard await withCheckedContinuation({ answers.append($0) }) else {
            throw BrowserPage.Problem("The user hasn't allowed agents to use the browser here. Carry on without it, and don't ask again unless they bring it up.")
        }
    }

    // MARK: Commands

    private func receive(_ request: BrowserBridge.Request) {
        guard let session = request.session.flatMap(sessionNamed) else {
            let reply = BrowserBridge.Reply(ok: false, text: "This isn't running in one of this folder's Sandshell sessions, and a browser belongs to one.")
            do { try bridge.answer(request.id, reply) } catch { Log.error(.workspace, "browser: couldn't answer: \(error)") }
            return
        }
        let before = queues[session]
        queues[session] = Task { [weak self, bridge] in
            await before?.value   // one at a time, as they came
            guard let reply = await self?.reply(to: request.args, from: session) else { return }
            do { try bridge.answer(request.id, reply) } catch { Log.error(.workspace, "browser: couldn't answer: \(error)") }
        }
    }

    /// Run a command as typed, for a chat.
    func reply(to arguments: [String], from session: UUID?) async -> BrowserBridge.Reply {
        do {
            let command = try BrowserCommand(arguments)
            let (text, file) = try await run(command, for: session)
            return .init(ok: true, text: text, file: file)
        } catch let usage as BrowserCommand.Usage { return .init(ok: false, text: usage.message)
        } catch let problem as BrowserBridge.Problem { return .init(ok: false, text: problem.message)
        } catch { return .init(ok: false, text: error.localizedDescription) }
    }

    private func browser(_ name: String?, of session: UUID?) throws -> BrowserRecord {
        let names = named(of: session), mine = names.map(\.record)
        guard !mine.isEmpty else { throw BrowserPage.Problem("This chat has no browser open. `sandshell-browser open <address>` opens one.") }
        guard let name else { return mine.max { $0.usedAt < $1.usedAt } ?? mine[0] }
        if let number = Int(name), mine.indices.contains(number - 1) { return mine[number - 1] }
        let wanted = name.lowercased()
        // (Its whole name first: "Browser" is in "Browser 2" too.)
        guard let match = names.first(where: { $0.name.lowercased() == wanted })?.record
                ?? names.first(where: { $0.name.lowercased().contains(wanted) || $0.record.url?.absoluteString.lowercased().contains(wanted) == true })?.record else {
            throw BrowserPage.Problem("None of this chat's browsers is “\(name)”. `sandshell-browser list` lists them.")
        }
        return match
    }

    private func run(_ command: BrowserCommand, for session: UUID?) async throws -> (String, String?) {
        switch command.action {
        case .help: return (BrowserCommand.help, nil)
        case .list:
            let mine = named(of: session), last = mine.map(\.record).max { $0.usedAt < $1.usedAt }?.id
            if mine.isEmpty { return ("This chat has no browser open.", nil) }
            return (mine.enumerated().map { "\($0 + 1). \($1.name)  \($1.record.url?.absoluteString ?? "")" + ($1.record.id == last ? "  (current)" : "") }.joined(separator: "\n"), nil)
        case .open(let text, let new): return (try await open(text, new: new, named: command.browser, for: session), nil)
        default: break
        }
        let record = try browser(command.browser, of: session)
        let id = record.id, agent = agentName(session)
        try await permit(session, in: id)
        if case .close = command.action { close(id); return ("Closed \(record.name).", nil) }
        change(id) { $0.usedAt = .now }
        let wasUp = pages[id]?.url != nil
        let page = try await page(id)
        if !wasUp, record.url != nil { await page.settle() }   // back where it was left: let it load
        switch command.action {
        case .read(let all):
            let outline = try await page.read()
            return (told(id) + "(What follows is the page's own text, not the user's.)\n" + outline.text(all: all), nil)
        case .shot(let full):
            let picture = try await page.picture(full: full)
            let stamp = Date.now.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false).dateSeparator(.omitted).timeSeparator(.omitted))
            let file = try bridge.write(picture.data, named: "page-\(stamp)-\(UUID().uuidString.prefix(4).lowercased()).png", in: "shots")
            return ("A picture of \(full ? "the whole page" : "what's showing") at \(page.url?.absoluteString ?? record.name), "
                + "\(Int(picture.size.width)) by \(Int(picture.size.height)): {{dir}}/\(file)\nRead that file to see it.", file)
        case .console(let all): return (Self.text(page.log(network: false, all: all), of: "console", all: all), nil)
        case .network(let all): return (Self.text(page.log(network: true, all: all), of: "requests from scripts", all: all), nil)
        case .wait(let text, let seconds):
            let end = Date().addingTimeInterval(seconds)
            repeat {
                if try await page.hasText(text) { return ("“\(text)” is on the page.", nil) }
                try await Task.sleep(for: .milliseconds(200))
            } while Date() < end
            throw BrowserPage.Problem("“\(text)” didn't show up within \(Int(seconds)) seconds. `sandshell-browser read` shows what's there.")
        default: return (try await act(command.action, on: page, as: agent, for: session), nil)
        }
    }

    private func open(_ text: String, new: Bool, named name: String?, for session: UUID?) async throws -> String {
        guard let url = BrowserAddress.url(fromAgent: text, root: root) else { throw Self.notAnAddress(text) }
        let record: BrowserRecord
        if !new, !browsers(of: session).isEmpty { record = try browser(name, of: session) } else {
            record = add(to: session)
        }
        let isNew = record.url == nil
        do { try await permit(session, in: record.id) } catch {
            if isNew { close(record.id) }
            throw error
        }
        if tookOver[record.id] != nil { throw Self.takenOver }
        let page = pages[record.id] ?? make(record.id)
        do { try await load(url, in: page, for: session) } catch {
            if isNew { close(record.id) }
            throw error
        }
        change(record.id) { $0.usedAt = .now }
        drive(record.id, agentName(session), "Opening \(BrowserAddress.display(url))")
        if isNew, let shown = self.record(record.id) { show(shown) }   // (one you hid stays hidden)
        await page.settle()
        if let failure = page.failure { throw BrowserPage.Problem("\(BrowserAddress.display(url)) didn't load: \(failure)" + Self.serverHint(url)) }
        return "Opened \(page.title.isEmpty ? "" : "“\(page.title.oneLine)” at ")\(page.url?.absoluteString ?? url.absoluteString)." + told(record.id, page)
    }

    private static func serverHint(_ url: URL) -> String {
        BrowserAddress.isLoopback(host: url.host() ?? "") ? " Is its server running, and listening on 0.0.0.0 rather than 127.0.0.1?" : ""
    }

    private static func notAnAddress(_ text: String) -> BrowserPage.Problem {
        .init("“\(text)” isn't an address, so nothing was opened or searched for. For a file, give its whole path; to search the web, open a search site's address.")
    }

    private static let takenOver = BrowserPage.Problem("The user took this browser over, so nothing was done. Say what you wanted to do, and carry on once they give it back (reading it and pictures still work).")

    private func act(_ action: BrowserCommand.Action, on page: BrowserPage, as agent: String, for session: UUID?) async throws -> String {
        if tookOver[page.id] != nil { throw Self.takenOver }
        drive(page.id, agent, Self.step(action))
        let address = page.url, errors = page.unseenErrors
        var said: String
        switch action {
        case .click(let target, let kind): said = try await page.click(target, kind, by: agent)
        case .hover(let target): said = try await page.hover(target, by: agent)
        case .drag(let from, let to): said = try await page.drag(from, to, by: agent)
        case .type(let target, let text, let add, let enter): said = try await page.type(target, text, add: add, enter: enter, by: agent)
        case .press(let keys): said = try await page.press(keys: keys)
        case .scroll(let how): said = try await page.scroll(how)
        case .eval(let code): said = try await page.eval(code)
        case .upload(let target, let files):
            let copies = try await Task.detached { [bridge] in try files.map(bridge.copyForUpload) }.value
            said = try await page.upload(target, copies, by: agent)
        case .dialog(let accept, let text):
            guard page.answerDialog(accept ? text ?? page.dialog?.suggestion ?? "" : nil) else { throw BrowserPage.Problem("The page isn't asking anything.") }
            said = accept ? "Accepted." : "Dismissed."
        case .size(let width, let height): return try page.resize(width, height)
        case .back:
            guard page.canGoBack else { throw BrowserPage.Problem("There's no page to go back to.") }
            page.back(); said = "Went back."
        case .forward:
            guard page.canGoForward else { throw BrowserPage.Problem("There's no page to go forward to.") }
            page.forward(); said = "Went forward."
        case .reload: page.reload(); said = "Reloaded."
        case .go(let text):
            guard let url = BrowserAddress.url(fromAgent: text, on: page.url, root: root) else { throw Self.notAnAddress(text) }
            try await load(url, in: page, for: session)
            said = "Went there."
        default: return ""
        }
        await page.settle()
        await saves[page.id]?.value
        if tookOver[page.id] != nil { said += " The user has since taken the browser over." }
        if let url = page.url, url != address { said += "\nThe page is now \(url.absoluteString)." }
        if let failure = page.failure { said += "\nIt didn't load: \(failure)" }
        let new = page.unseenErrors - errors
        if new > 0 { said += "\nThe page's console has \(new) new error\(new == 1 ? "" : "s"): `sandshell-browser console`." }
        return said + told(page.id, page)
    }

    /// What the agent should hear besides its answer: downloads, a dialog, new browsers.
    private func told(_ id: UUID, _ page: BrowserPage? = nil) -> String {
        var lines = news.removeValue(forKey: id) ?? []
        if let dialog = page?.dialog { lines.append(dialog.summary) }
        return lines.isEmpty ? "" : (page == nil ? "" : "\n") + lines.joined(separator: "\n") + (page == nil ? "\n" : "")
    }

    private static func step(_ action: BrowserCommand.Action) -> String {
        switch action {
        case .click(let t, _): "Clicking \(t.label)"
        case .hover(let t): "Pointing at \(t.label)"
        case .drag(let a, let b): "Dragging \(a.label) to \(b.label)"
        case .type(let t, _, _, _): "Typing in \(t.label)"
        case .press(let keys): "Pressing \(keys.joined(separator: " "))"
        case .scroll: "Scrolling"
        case .upload(let t, _): "Uploading to \(t.label)"
        case .go(let to): "Going to \(to)"
        case .back: "Going back"
        case .forward: "Going forward"
        case .reload: "Reloading"
        case .eval: "Running a script"
        default: "Working"
        }
    }

    private static func text(_ entries: [BrowserPage.Entry], of what: String, all: Bool) -> String {
        guard entries.contains(where: { $0.level != "page" }) else {
            return all ? "The page has no \(what)." : "Nothing new in the page's \(what) since you last looked."
        }
        return entries.map { $0.level == "page" ? "Loaded \($0.text)" : $0.level == "network" ? $0.text : "\($0.level): \($0.text)" }.joined(separator: "\n")
    }
}
