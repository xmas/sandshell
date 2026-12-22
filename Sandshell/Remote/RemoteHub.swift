import AppKit
import Combine
import Foundation

/// Remote Control's view of the app: the chats devices may see (every open
/// window's chats with Remote Control on, plus the DEBUG check session), each
/// device's event stream, and the commands devices send — which call the same
/// `ChatSession` methods the window does. Runs the server while there's
/// anything to serve.
@MainActor
final class RemoteHub: ObservableObject {
    static let shared = RemoteHub()

    /// The port devices use (`SandshellRemotePort` overrides it; 0: any free one).
    static let defaultPort: UInt16 = 47820

    /// One chat a device can open.
    private struct Source {
        let chat: ChatSession
        let summary: () -> RemoteWire.SessionSummary
    }

    /// One device's event stream, following one session (or none: just the list).
    private final class Subscriber {
        let stream: HTTPServer.EventStream
        let session: UUID?
        /// The paired device it belongs to (nil: this Mac).
        let device: UUID?
        /// How many of the chat's last items its states carry (Show Earlier asks for more).
        let itemLimit: Int
        init(stream: HTTPServer.EventStream, session: UUID?, device: UUID?, itemLimit: Int) {
            self.stream = stream
            self.session = session
            self.device = device
            self.itemLimit = itemLimit
        }
    }

    private var sources: [UUID: Source] = [:]
    private var refreshScheduled = false
    private var folderLook: AnyCancellable?
    private var subscribers: [ObjectIdentifier: Subscriber] = [:]
    private var lastSummaries: [RemoteWire.SessionSummary] = []

    private var server: HTTPServer?
    private var serverStarting = false
    /// Where devices reach the server, once it's up (nil: not serving).
    @Published private(set) var port: UInt16?
    /// Something wants the server up (a session with Remote Control on, a
    /// pairing, the check session).
    private var servingWanted = false
    /// Remote Control at all (Settings ▸ General): off, nothing is served, no
    /// chat shows its antenna, and sessions' switches are left as they were.
    @Published private(set) var isEnabled = UserDefaults.standard.object(forKey: "remoteControlEnabled") as? Bool ?? true
    /// Posted when `isEnabled` changes (panes show or hide the antenna).
    static let enabledChanged = Notification.Name("SandshellRemoteControlEnabledChanged")
    /// Listen on the home network too (paired devices only), not just this Mac.
    @Published private(set) var homeNetwork = UserDefaults.standard.bool(forKey: "remoteHomeNetwork")
    /// Answer on the tailnet too (paired devices only): reach a chat from anywhere.
    @Published private(set) var tailscaleOn = UserDefaults.standard.bool(forKey: "remoteTailscale")
    /// This Mac on Tailscale, last read (nil: not installed, or not read yet).
    @Published private(set) var tailscale: Tailscale.Status?
    /// The tailnet's names for this Mac, while Tailscale is on and connected.
    var tailnetNames: [String] { tailscaleOn ? tailscale?.hosts ?? [] : [] }
    private var tailscaleTimer: Timer?
    private var routes: RemoteRoutes?

    #if DEBUG
    /// The check session: a fake agent a device's /check page drives.
    private(set) var checkChat: ChatSession?
    private let checkID = UUID()
    #endif

    private init() {
        // A folder's look changed: devices' lists wear its color (`FolderColors`).
        folderLook = NotificationCenter.default.publisher(for: RootFolderStore.didChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.setNeedsRefresh() } }
    }

    // MARK: Sources

    /// Re-read which chats devices may see (soon, once for a burst of changes).
    func setNeedsRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.refreshScheduled = false
            self.refresh()
        }
    }

    /// Turn Remote Control on or off for the whole app. Off: the server stops
    /// now (devices are cut off), pairing ends; each chat's switch keeps its
    /// state for when it's back on.
    func setEnabled(_ on: Bool) {
        guard on != isEnabled else { return }
        isEnabled = on
        UserDefaults.standard.set(on, forKey: "remoteControlEnabled")
        Log.info(.app, "remote: Remote Control \(on ? "enabled" : "disabled")")
        if !on {
            RemotePairing.shared.cancel()
            refresh()
            stopServer()
        } else {
            refresh()
        }
        NotificationCenter.default.post(name: Self.enabledChanged, object: self)
    }

    func refresh() {
        var found: [UUID: Source] = [:]
        var anyRemote = false
        for surfaces in SessionSurfaces.live where isEnabled {
            let controller = surfaces.controller
            anyRemote = anyRemote || !controller.remoteSessions.isEmpty
            for (id, view) in surfaces.chats {
                guard let session = controller.session(id: id), session.isRemote else { continue }
                let chat = view.session
                found[id] = Source(chat: chat, summary: { [weak controller, weak chat] in
                    let session = controller?.session(id: id) ?? session
                    return RemoteWire.SessionSummary(
                        id: id, name: controller?.displayName(of: session) ?? session.displayName,
                        agent: session.agent.rawValue, agentName: session.agent.displayName,
                        folder: session.workdir.tildeAbbreviated,
                        phase: chat.map { .init($0.phase) } ?? .closed, waiting: chat?.waitingFor, isCheck: false,
                        permission: RemoteWire.permission(chat?.permission), question: RemoteWire.question(chat?.question),
                        color: controller.map { .init($0.rootProfile) })
                })
            }
        }
        #if DEBUG
        if let checkChat, isEnabled {
            let id = checkID
            found[id] = Source(chat: checkChat, summary: { [weak checkChat] in
                RemoteWire.SessionSummary(id: id, name: "Remote check", agent: AgentKind.claude.rawValue,
                                          agentName: "Fake agent", folder: "(no sandbox)",
                                          phase: checkChat.map { .init($0.phase) } ?? .closed,
                                          waiting: checkChat?.waitingFor, isCheck: true,
                                          permission: RemoteWire.permission(checkChat?.permission),
                                          question: RemoteWire.question(checkChat?.question))
            })
        }
        #endif
        for id in Set(sources.keys).subtracting(found.keys) {
            sources[id]?.chat.feed.stopListening(self)
            for sub in subscribers.values where sub.session == id { sub.stream.send("gone", ["session": id]) }
        }
        var started: [UUID] = []
        for (id, source) in found where sources[id]?.chat !== source.chat {
            sources[id]?.chat.feed.stopListening(self)
            // What changed, to the devices following it (`ChatFeed`).
            source.chat.feed.listen(self) { hub, event in hub.forward(event, of: id) }
            started.append(id)
        }
        sources = found
        // The session's chat was relaunched (a new one), or is shared again (or
        // for the first time, to a device that opened it before: it was told
        // "gone", and patches alone left it a transcript with no history):
        // its followers start over.
        for id in started {
            guard let source = sources[id] else { continue }
            let first = source.chat.feed.state()
            for sub in subscribers.values where sub.session == id { sub.stream.send("state", state(of: source, first, for: sub)) }
        }
        broadcastSummaries()
        servingWanted = isEnabled && (!found.isEmpty || anyRemote || RemotePairing.shared.current != nil)
        setServing(servingWanted)
    }

    var summaries: [RemoteWire.SessionSummary] {
        sources.values.map { $0.summary() }.sorted {
            $0.isCheck != $1.isCheck ? !$0.isCheck : $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    /// An agent's note (`sandshell-notify`): to every device listening, if
    /// its session is one they may see.
    func alert(session: UUID, title: String, message: String) {
        guard sources[session] != nil else { return }
        let alert = RemoteWire.Alert(session: session, title: title, message: message)
        for sub in subscribers.values { sub.stream.send("alert", alert) }
    }

    private func broadcastSummaries() {
        let now = summaries
        guard now != lastSummaries else { return }
        lastSummaries = now
        for sub in subscribers.values { sub.stream.send("sessions", now) }
    }

    // MARK: Changes

    /// A chat's change, to the devices following it; the list's summaries too
    /// (its phase, what it waits for).
    private func forward(_ event: ChatFeed.Event, of id: UUID) {
        guard let source = sources[id] else { return }
        let followers = subscribers.values.filter { $0.session == id }
        if !followers.isEmpty {
            switch event {
            case .state(let now):
                for sub in followers { sub.stream.send("state", state(of: source, now, for: sub)) }
            case .patch(let patch):
                for sub in followers { sub.stream.send("patch", patch) }
            }
        }
        broadcastSummaries()
    }

    /// A session's state as a device first sees it (its last `limit` items):
    /// the base of the next patch (`ChatFeed.state` sends what's pending to
    /// those following first).
    private func state(_ id: UUID, _ source: Source, limit: Int = RemoteWire.initialItemLimit) -> RemoteWire.State {
        state(of: source, source.chat.feed.state(), limit: limit)
    }

    private func state(of source: Source, _ now: ChatFeed.Snapshot, for sub: Subscriber) -> RemoteWire.State {
        state(of: source, now, limit: sub.itemLimit)
    }

    private func state(of source: Source, _ now: ChatFeed.Snapshot, limit: Int) -> RemoteWire.State {
        RemoteWire.State(session: source.summary(), status: now.status, items: now.items, limit: limit, rev: now.rev)
    }

    func state(_ id: UUID) -> RemoteWire.State? {
        sources[id].map { state(id, $0) }
    }

    // MARK: Devices

    struct Hello: Encodable {
        var version = RemoteWire.version
        let host: String
        let sessions: [RemoteWire.SessionSummary]
        /// The paired device asking, by name (nil: this Mac).
        var device: String?
    }

    static var hostName: String { Host.current().localizedName ?? "Mac" }

    func hello(for caller: RemoteRoutes.Caller) -> Hello {
        Hello(host: Self.hostName, sessions: summaries,
              device: caller.deviceID.flatMap { id in RemoteDevices.shared.devices.first { $0.id == id }?.name })
    }

    /// A device opened an event stream (following `session`, if it named
    /// one, with its last `items` items).
    func attach(_ stream: HTTPServer.EventStream, following session: UUID?, items: Int = RemoteWire.initialItemLimit,
                caller: RemoteRoutes.Caller = .thisMac) {
        // Its first state, before it's following: what's pending goes to those
        // already following first, so they keep their place (not to it).
        let first = session.flatMap { id in sources[id].map { state(id, $0, limit: items) } }
        let sub = Subscriber(stream: stream, session: session, device: caller.deviceID, itemLimit: items)
        let key = ObjectIdentifier(sub)
        subscribers[key] = sub
        let previous = stream.onClose
        stream.onClose = { [weak self] in
            previous?()
            self?.subscribers[key] = nil
            Log.info(.app, "remote: \(stream.peer) stopped following\(session.map { " \($0)" } ?? " the list")")
        }
        Log.info(.app, "remote: \(stream.peer) following\(session.map { " \($0)" } ?? " the list")")
        stream.send("hello", hello(for: caller))
        guard let session else { return }
        if let first {
            stream.send("state", first)
        } else {
            stream.send("gone", ["session": session])
        }
    }

    /// Unpair a device: its token stops working and its open streams close.
    func revoke(_ device: UUID) {
        RemoteDevices.shared.revoke(device)
        for sub in subscribers.values where sub.device == device { sub.stream.close() }
    }

    /// Open pairing (the server comes up for it while it's open): the offer
    /// a device answers.
    @discardableResult
    func startPairing() -> RemotePairing.Offer {
        let offer = RemotePairing.shared.start()
        refresh()
        // Once it runs out, nothing needs the server for it.
        DispatchQueue.main.asyncAfter(deadline: .now() + RemotePairing.lifetime + 1) { [weak self] in self?.refresh() }
        return offer
    }

    func cancelPairing() {
        RemotePairing.shared.cancel()
        refresh()
    }

    // MARK: Commands

    enum CommandError: Error {
        /// No such session (or Remote Control is off for it).
        case notFound
        /// The chat is closed.
        case closed
        /// What was answered isn't being asked any more.
        case stale
        case invalid(String)
        /// Another app (its name) is mid-turn in the conversation: sending now forks it.
        case busy(String)
    }

    private func chat(_ id: UUID) throws(CommandError) -> ChatSession {
        guard let chat = sources[id]?.chat else { throw .notFound }
        return chat
    }

    func chatToDrive(_ id: UUID) throws(CommandError) -> ChatSession { try chat(id) }

    /// Devices' sends so far, by the id each page gave its message.
    let sends = SendLog()

    @discardableResult
    func send(_ id: UUID, text: String, images: [ChatAttachment], client: String? = nil) throws(CommandError) -> RemoteWire.Sent {
        try sends.send(chat(id), text: text, images: images, client: client)
    }

    /// What devices' messages came to, by the id each page gave its message
    /// (`client`): a page that sends one again — the connection dropped before
    /// the answer came — gets the same answer, and it isn't sent twice.
    @MainActor
    final class SendLog {
        /// The last this many are remembered (a page retries within seconds).
        static let limit = 64
        private var replies: [(key: String, reply: RemoteWire.Sent)] = []

        func send(_ chat: ChatSession, text: String, images: [ChatAttachment],
                  client: String?, onMac: Bool = false, anyway: Bool = false) throws(CommandError) -> RemoteWire.Sent {
            let key = client.flatMap { $0.isEmpty ? nil : "\(chat.feedID.uuidString)/\($0)" }
            if let key, let done = replies.first(where: { $0.key == key }) { return done.reply }
            // A command you run yourself (`!`, `&`) isn't a turn: it forks nothing.
            if !anyway, chat.otherAppIsWorking, ChatSession.localCommand(text) == nil { throw .busy(chat.otherWriterName) }
            let reply = try RemoteHub.send(chat, text: text, images: images, onMac: onMac)
            if let key {
                replies.append((key, reply))
                if replies.count > Self.limit { replies.removeFirst(replies.count - Self.limit) }
            }
            return reply
        }
    }

    @discardableResult
    /// `onMac`: from the chat in Sandshell's own window, not a device.
    static func send(_ chat: ChatSession, text: String, images: [ChatAttachment],
                     onMac: Bool = false) throws(CommandError) -> RemoteWire.Sent {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !images.isEmpty else {
            throw .invalid("Nothing to send")
        }
        // `&` runs a command on the Mac itself: only from the Mac, never a paired device.
        if !onMac, case .mac? = ChatSession.localCommand(text) {
            throw .invalid("& runs commands on the Mac, so only from Sandshell on the Mac. ! runs them in the sandbox.")
        }
        let shown = chat.items.count, queued = chat.queue.items.count
        guard chat.submit(text: text, attachments: images) else { throw .closed }
        return sent(by: chat, itemsBefore: shown, queuedBefore: queued)
    }

    /// The files a page's message mentions (`@path`), to go with it: only ones
    /// that are there, inside the chat's folder (by their real paths: a link
    /// out of it isn't).
    static func mentioned(_ paths: [String], in chat: ChatSession) -> [ChatAttachment] {
        let root = URL(filePath: chat.workdir, directoryHint: .isDirectory)
        let base = root.realPath.hasSuffix("/") ? root.realPath : root.realPath + "/"
        return paths.prefix(50).compactMap { path in
            let url = root.appending(path: path, directoryHint: .notDirectory).standardizedFileURL
            guard !path.isEmpty, FileManager.default.fileExists(atPath: url.path(percentEncoded: false)),
                  url.realPath.hasPrefix(base) else { return nil }
            return ChatAttachment(kind: .file(url))
        }
    }

    /// What a message just submitted made: the item it added (your message,
    /// or a `!` command's card), else whether it went into the queue.
    static func sent(by chat: ChatSession, itemsBefore: Int, queuedBefore: Int) -> RemoteWire.Sent {
        let added = chat.items.dropFirst(itemsBefore)
        let message = added.last(where: { if case .user = $0 { true } else { false } }) ?? added.last
        if let message { return RemoteWire.Sent(item: message.id) }
        return RemoteWire.Sent(queued: chat.queue.items.count > queuedBefore ? true : nil)
    }

    func cancel(_ id: UUID) throws(CommandError) {
        try chat(id).cancel()
    }

    func answerPermission(_ id: UUID, permission: String, option: String?) throws(CommandError) {
        try Self.answerPermission(chat(id), permission: permission, option: option)
    }

    static func answerPermission(_ chat: ChatSession, permission: String, option: String?) throws(CommandError) {
        guard let p = chat.permission, p.id.compactString == permission else { throw .stale }
        if let option, !p.options.contains(where: { $0.id == option }) { throw .invalid("No such option") }
        chat.answerPermission(p, optionID: option)
    }

    func answerQuestion(_ id: UUID, question: String, answer: AgentQuestion.Answer) throws(CommandError) {
        try Self.answerQuestion(chat(id), question: question, answer: answer)
    }

    /// `onMac`: from Sandshell's own window; a device has opened a sign-in link itself.
    static func answerQuestion(_ chat: ChatSession, question: String, answer: AgentQuestion.Answer,
                               onMac: Bool = false) throws(CommandError) {
        guard let q = chat.question, q.id == question else { throw .stale }
        chat.answerQuestion(q, answer, opensLink: onMac)
    }

    /// Whether this folder's agents may use browsers. A device can say not now;
    /// a yes lasts, and lets agents act as you on sites, so it's the Mac's.
    static func answerBrowser(_ chat: ChatSession, allow: Bool, onMac: Bool) throws(CommandError) {
        guard chat.browserAsk != nil, let answer = chat.onBrowserAnswer else { throw .stale }
        guard onMac || !allow else { throw .invalid("Allow browsers from Sandshell on the Mac") }
        answer(allow)
    }

    /// A host the chat's own sandbox waits for. For that sandbox a device may
    /// answer; a rule for every sandbox is the Mac's to make.
    static func answerNetwork(_ chat: ChatSession, request id: String, answer: String, onMac: Bool) throws(CommandError) {
        guard let request = chat.networkRequests.first(where: { $0.id == id }), let respond = chat.onNetworkAnswer else {
            throw .stale
        }
        guard let answer = NetworkAnswer(rawValue: answer), request.answers.contains(answer) else { throw .invalid("No such answer") }
        guard onMac || !answer.isEverywhere else { throw .invalid("Answer for all sandboxes from Sandshell on the Mac") }
        respond(request, answer)
    }

    /// The message Claude refused the sign-in for, once more; its text back
    /// instead when it had files (they aren't kept).
    static func sendAgain(_ chat: ChatSession) throws(CommandError) -> RemoteWire.Unqueued {
        guard chat.signInHelp != nil else { throw .stale }
        return RemoteWire.Unqueued(text: chat.sendLastAgain())
    }

    static func reconnect(_ chat: ChatSession) throws(CommandError) {
        guard chat.needsReconnect, let reconnect = chat.onReconnect else { throw .stale }
        guard reconnect() else { throw .invalid("Open this chat in Sandshell on the Mac to reconnect it") }
    }

    /// Take a waiting message out: dropped, or (`editing`) back to the page.
    /// What it had attached goes with it: pictures to a device, all of it to
    /// the window (`unmentioned`, which holds it there).
    static func unqueue(_ chat: ChatSession, id: String, editing: Bool, onMac: Bool) throws(CommandError) -> RemoteWire.Unqueued {
        guard let prompt = chat.queue.items.first(where: { $0.id.uuidString == id }) else {
            throw .invalid("That message has already gone")
        }
        guard editing else {
            chat.unqueue(prompt.id)
            return RemoteWire.Unqueued()
        }
        let rest = unmentioned(prompt, in: chat)
        var images: [RemoteWire.Unqueued.Image] = []
        if !onMac {
            for attachment in rest {
                guard case .image(let data, let type, let name) = attachment.kind else {
                    throw .invalid("It has files from the Mac with it: edit it in Sandshell there")
                }
                images.append(.init(name: name, mimeType: type, data: data.base64EncodedString()))
            }
        }
        chat.unqueue(prompt.id)
        return RemoteWire.Unqueued(text: prompt.text, files: prompt.attachments.compactMap { mention($0, by: prompt, in: chat) },
                                   images: images.isEmpty ? nil : images)
    }

    /// What a queued message has attached beyond the files its text mentions.
    static func unmentioned(_ prompt: QueuedPrompt, in chat: ChatSession) -> [ChatAttachment] {
        prompt.attachments.filter { mention($0, by: prompt, in: chat) == nil }
    }

    /// The path in the chat's folder a message mentions this file by (`mentioned`'s other way round).
    private static func mention(_ attachment: ChatAttachment, by prompt: QueuedPrompt, in chat: ChatSession) -> String? {
        guard case .file(let url) = attachment.kind else { return nil }
        let folder = URL(filePath: chat.workdir, directoryHint: .isDirectory).standardizedFileURL.path(percentEncoded: false)
        let base = folder.hasSuffix("/") ? folder : folder + "/"
        let path = url.standardizedFileURL.path(percentEncoded: false)
        guard path.hasPrefix(base) else { return nil }
        let relative = String(path.dropFirst(base.count))
        return prompt.text.contains("@" + relative) ? relative : nil
    }

    func setMode(_ id: UUID, mode: String) throws(CommandError) {
        try Self.setMode(chat(id), mode: mode)
    }

    static func setMode(_ chat: ChatSession, mode: String) throws(CommandError) {
        guard chat.modes.contains(where: { $0.id == mode }) else { throw .invalid("No such mode") }
        chat.setMode(mode)
    }

    /// Claude's model ("" Default; one the catalog lacks is kept, as the
    /// window's Other model id… keeps it): the folder's from now on, and the
    /// chat relaunches on it (`ChatSession.pickClaudeModel`).
    static func pickClaudeModel(_ chat: ChatSession, model: String) throws(CommandError) {
        guard chat.agent == .claude, chat.applyClaudeModel != nil else { throw .invalid("No Claude model to choose here") }
        let id = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.contains(where: \.isWhitespace) else { throw .invalid("A model id can’t contain spaces") }
        let menu = ClaudeModelCatalog.shared.menu
        if !id.isEmpty, !(menu.current + menu.older).contains(where: { $0.id == id }) {
            ClaudeModelCatalog.shared.addCustom(id)
        }
        chat.pickClaudeModel(id.isEmpty ? nil : id)
    }

    /// Claude's effort ("" Default): the folder's from now on; the chat changes it live.
    static func pickClaudeEffort(_ chat: ChatSession, effort: String) throws(CommandError) {
        guard chat.agent == .claude, chat.applyClaudeEffort != nil else { throw .invalid("No Claude effort to choose here") }
        guard effort.isEmpty || ClaudeEffortChoice.catalog.contains(where: { $0.id == effort }) else {
            throw .invalid("No such effort level")
        }
        chat.pickClaudeEffort(effort.isEmpty ? nil : effort)
    }

    /// The agent's own model (`Status.models`; Claude's is the Mac's chooser).
    static func setModel(_ chat: ChatSession, model: String) throws(CommandError) {
        guard chat.agent != .claude, chat.models.contains(where: { $0.id == model }) else { throw .invalid("No such model") }
        chat.setModel(model)
    }

    func image(_ id: UUID, item: String, index: Int) -> Data? {
        sources[id].flatMap { $0.chat.image(item: item, index: index) }
    }

    // MARK: Check reports

    /// What a device's /check page found.
    struct CheckReport: Codable, Sendable {
        struct Result: Codable, Sendable { let name: String; let ok: Bool; let detail: String? }
        let device: String
        let userAgent: String
        let results: [Result]
        var peer: String?
        var at: Date?
        var passed: Bool { results.allSatisfy(\.ok) }
    }

    /// The latest report from each device (by browser), newest last.
    private(set) var checkReports: [CheckReport] = []

    func record(_ report: CheckReport, from peer: String) {
        var report = report
        report.peer = peer
        report.at = .now
        checkReports.removeAll { $0.userAgent == report.userAgent }
        checkReports.append(report)
        let failed = report.results.filter { !$0.ok }
        Log.info(.app, "remote: check from \(report.device) (\(peer)): "
                 + (failed.isEmpty ? "all \(report.results.count) passed"
                                   : "\(failed.count) of \(report.results.count) failed — "
                                     + failed.map(\.name).joined(separator: "; ")))
    }

    // MARK: Server

    private func setServing(_ wanted: Bool) {
        if wanted {
            stopping?.cancel()
            stopping = nil
            guard server == nil, !serverStarting else { return }
            serverStarting = true
            Task { await startServer() }
        } else if server != nil, stopping == nil {
            // A moment's grace: devices hear why their session went, and a
            // switch turned straight back on keeps the same server.
            let stop = DispatchWorkItem { [weak self] in self?.stopServer() }
            stopping = stop
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: stop)
        }
    }
    private var stopping: DispatchWorkItem?

    private func stopServer() {
        stopping = nil
        guard let server else { return }
        server.stop()
        self.server = nil
        routes = nil
        subscribers = [:]
        port = nil
        Log.info(.app, "remote: stopped serving")
    }

    /// Let paired devices on the home network in (or keep it to this Mac):
    /// a running server starts again listening the new way.
    func setHomeNetwork(_ on: Bool) {
        guard on != homeNetwork else { return }
        homeNetwork = on
        UserDefaults.standard.set(on, forKey: "remoteHomeNetwork")
        Log.info(.app, "remote: home network \(on ? "on" : "off")")
        guard server != nil else { return }
        stopServer()
        setServing(servingWanted)
    }

    /// Answer on the tailnet too (or stop): a running server starts again
    /// listening the new way.
    func setTailscale(_ on: Bool) {
        guard on != tailscaleOn else { return }
        tailscaleOn = on
        UserDefaults.standard.set(on, forKey: "remoteTailscale")
        Log.info(.app, "remote: Tailscale \(on ? "on" : "off")")
        refreshTailscale()
        guard server != nil else { return }
        stopServer()
        setServing(servingWanted)
    }

    /// Read Tailscale's state again (and again every half minute while it's on:
    /// it connects and disconnects on its own).
    func refreshTailscale() {
        tailscaleTimer?.invalidate()
        tailscaleTimer = nil
        Task {
            let status = await Tailscale.status()
            guard status != tailscale else { return }
            tailscale = status
            routes?.tailnetNames = tailnetNames
            Log.info(.app, "remote: Tailscale " + (status.map { $0.running ? "connected as \($0.dnsName ?? "?")" : "not connected" }
                                                    ?? "not installed"))
        }
        guard tailscaleOn else { return }
        tailscaleTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshTailscaleQuietly() }
        }
        tailscaleTimer?.tolerance = 5
    }

    private func refreshTailscaleQuietly() {
        Task {
            let status = await Tailscale.status()
            guard status != tailscale else { return }
            tailscale = status
            routes?.tailnetNames = tailnetNames
        }
    }

    /// Listen beyond this Mac (the home network, or the tailnet).
    private var listensBeyondLoopback: Bool { homeNetwork || tailscaleOn }

    /// Where devices can open the server now (nil: not serving).
    var addresses: [RemoteAddresses.Address] {
        guard let port else { return [] }
        return RemoteAddresses.current(port: port, homeNetwork: homeNetwork,
                                       tailnet: tailscaleOn ? tailscale?.shareHosts ?? [] : [])
    }

    private func startServer() async {
        defer { serverStarting = false }
        // (`integer(forKey:)` also reads a `-SandshellRemotePort 47830` argument, which is text.)
        let defaults = UserDefaults.standard
        let first = defaults.object(forKey: "SandshellRemotePort") == nil ? Self.defaultPort
            : UInt16(clamping: defaults.integer(forKey: "SandshellRemotePort"))
        // Another Sandshell may hold the usual port: take the next one.
        let candidates: [UInt16] = first == 0 ? [0] : (0..<10).map { first &+ $0 } + [0]
        let routes = RemoteRoutes(hub: self)
        let lan = homeNetwork, wide = listensBeyondLoopback
        routes.homeNetwork = lan
        routes.tailnetNames = tailnetNames
        if tailscaleOn, tailscale == nil { refreshTailscale() }
        for candidate in candidates {
            let server = HTTPServer(loopbackOnly: !wide, bonjourName: lan ? Self.hostName : nil) { routes.handle($0) }
            // Failed once up (after sleep, on a network change): Remote Control
            // was dead until switched off and on. Start another, in a moment.
            server.onFailed = { [weak self, weak server] in
                guard let self, let server, self.server === server else { return }
                self.stopServer()
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                    guard let self else { return }
                    self.setServing(self.servingWanted)
                }
            }
            do {
                let port = try await server.start(port: candidate)
                self.server = server
                self.routes = routes
                self.port = port
                routes.port = port
                Log.info(.app, "remote: serving on " + addresses.map(\.url.absoluteString).joined(separator: ", "))
                // Nothing to serve any more (turned off while it started), or
                // the home network was switched meanwhile.
                if !servingWanted || lan != homeNetwork || wide != listensBeyondLoopback {
                    stopServer()
                    setServing(servingWanted)
                }
                return
            } catch {
                server.stop()
                Log.info(.app, "remote: port \(candidate) unavailable (\(error.localizedDescription))")
            }
        }
        Log.error(.app, "remote: couldn't start the server")
    }

    /// The address to open on this Mac, while serving.
    var localURL: URL? { port.map { URL(string: "http://127.0.0.1:\($0)/")! } }

    /// A session's own address on this Mac, while serving.
    func localURL(for session: UUID) -> URL? {
        localURL?.appending(path: "s/\(session.uuidString)")
    }

    // MARK: The check session (DEBUG)

    #if DEBUG
    /// Start or stop the check session: a chat with the fake ACP agent (no
    /// sandbox, no tokens) that a device's /check page drives.
    func setCheckSession(_ on: Bool) {
        if on, checkChat == nil {
            guard let script = Self.fakeAgentScript else {
                Log.error(.app, "remote: the fake agent script isn't in the app bundle")
                return
            }
            let dir = FileManager.default.temporaryDirectory.appending(path: "sandshell-remote-check")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let chat = ChatSession(title: "Fake agent", agent: .claude, containerName: "remote-check",
                                   workdir: dir.path, home: dir.path, sessionID: checkID)
            chat.launchOverride = ("/usr/bin/python3", ["-I", script.path])
            checkChat = chat
            chat.start()
        } else if !on, let chat = checkChat {
            chat.close()
            checkChat = nil
        }
        refresh()
    }

    var checkSessionID: UUID { checkID }

    /// `remote/fake-acp-agent.py` in the app bundle.
    static var fakeAgentScript: URL? {
        Bundle.main.resourceURL.map { $0.appending(path: "remote/fake-acp-agent.py") }
            .flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
    }
    #endif
}
