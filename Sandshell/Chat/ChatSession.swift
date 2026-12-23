import AppKit
import ImageIO
import Combine
import Foundation
import Synchronization
import UniformTypeIdentifiers

/// One transcript entry, transport-agnostic: an ACP adapter (or any future
/// engine) is folded into these, and the transcript view only renders these.
enum ChatItem: Identifiable, Equatable {
    case user(id: UUID, text: String, attachments: [String])
    case agentText(id: String, text: String)
    case thought(id: String, text: String)
    case tool(ToolCall)
    case plan(id: UUID, entries: [PlanEntry])
    case notice(id: UUID, text: String, isError: Bool)
    /// An image the agent sent as message content.
    case image(id: UUID, data: Data)
    /// The files a turn changed (Claude's checkpoints), with Undo; `restored`
    /// once they've been put back.
    case fileChanges(turn: String, paths: [String], restored: Bool)

    /// The notice under a turn that was stopped, as it happens and when the
    /// chat is opened again.
    static let stoppedText = "You stopped this turn"

    var id: String {
        switch self {
        case .user(let id, _, _): "user-\(id)"
        case .agentText(let id, _): "text-\(id)"
        case .thought(let id, _): "thought-\(id)"
        case .tool(let call): "tool-\(call.id)"
        case .plan(let id, _): "plan-\(id)"
        case .notice(let id, _, _): "notice-\(id)"
        case .image(let id, _): "image-\(id)"
        case .fileChanges(let turn, _, _): "changes-\(turn)"
        }
    }

    /// The id for a new text (or thought) of message `message`: the message's
    /// id, or `<id>~2`, `<id>~3`… when an earlier one already has it — Claude's
    /// text before and after a tool call in one API message carries one id,
    /// and each item needs its own (a view keyed by id shows only one of them).
    static func newID(forMessage message: String, thought: Bool, in items: [ChatItem]) -> String {
        func itemID(_ id: String) -> String { thought ? "thought-\(id)" : "text-\(id)" }
        let taken = Set(items.lazy.map(\.id).filter { $0.hasPrefix(itemID(message)) })
        guard taken.contains(itemID(message)) else { return message }
        var n = 2
        while taken.contains(itemID("\(message)~\(n)")) { n += 1 }
        return "\(message)~\(n)"
    }

    /// Whether `id` is message `message`'s (its own id, or one `newID` made from it).
    static func id(_ id: String, isOfMessage message: String) -> Bool {
        guard id.hasPrefix(message) else { return false }
        let rest = id.dropFirst(message.count)
        return rest.isEmpty || (rest.first == "~" && rest.count > 1 && rest.dropFirst().allSatisfy { $0.isASCII && $0.isNumber })
    }

    struct ToolCall: Equatable {
        var id: String
        var title: String
        var kind: String
        var status: String          // pending | in_progress | completed | failed
        var output: String          // text content blocks, joined
        var diffs: [Diff]
        /// Image content (e.g. a Read of a PNG), decoded.
        var images: [Data] = []
        /// What the tool was given — the command, path or pattern — when it
        /// says more than the title.
        var input: String = ""
    }

    struct Diff: Equatable {
        var path: String
        var oldText: String?
        var newText: String
    }

    struct PlanEntry: Equatable {
        var content: String
        var status: String
    }
}

/// A permission prompt waiting on the user (ACP `session/request_permission`).
struct PendingPermission: Equatable {
    struct Option: Equatable { let id: String; let name: String; let kind: String }
    let id: JSONValue          // JSON-RPC request id to answer
    let title: String
    let options: [Option]
}

/// Something the user attached in the composer.
struct ChatAttachment: Equatable {
    enum Kind: Equatable { case file(URL), image(data: Data, mimeType: String, name: String) }
    let kind: Kind
    var displayName: String {
        switch kind {
        case .file(let url): url.lastPathComponent
        // A pasted one can be called just "Pasted image": the ending is how
        // the transcript tells a picture from a file (`ImageThumbnail.isImage`).
        case .image(_, let type, let name):
            ImageThumbnail.isImage(name) ? name : name + "." + (UTType(mimeType: type)?.preferredFilenameExtension ?? "png")
        }
    }
}

/// A native chat session driving one ACP agent process in a sandbox.
@MainActor
final class ChatSession: ObservableObject, ChatFeedSource {
    enum Phase: Equatable { case starting, ready, running, closed(String) }

    struct Usage: Equatable { var used: Int; var size: Int; var cost: Double? }
    struct Choice: Equatable { let id: String; let name: String }

    @Published private(set) var items: [ChatItem] = []
    @Published private(set) var phase: Phase = .starting {
        didSet {
            if (oldValue == .running) != (phase == .running), !retryingTurn { onWorkingChange?(phase == .running) }
            // A turn's plan is its own: none yet as one starts, gone when it ends.
            if (oldValue == .running) != (phase == .running), turnPlan != nil { turnPlan = nil }
            if phase != .starting { isCatchingUp = false; SbxClient.launchSettled(ownSessionID) }
            if (oldValue == .starting) != (phase == .starting) { timeStart() }
            if phase == .ready, oldValue != .ready { onSettled?() }
            if !retryingTurn { workingOn.phaseChanged(from: oldValue, to: phase) }
            if oldValue == .running, phase == .ready, let next = afterTurn {
                afterTurn = nil
                Task { next() }
            } else if oldValue == .running, phase == .ready, !queue.isEmpty {
                // Messages sent while the turn ran go now, in order, as one prompt.
                Task { [weak self] in
                    guard let self, self.phase == .ready, let (text, files) = self.queue.takeAll() else { return }
                    self.send(text: text, attachments: files)
                }
            }
            if case .closed(let why) = phase, oldValue != phase { onClosed?(why) }
        }
    }
    /// The plan (to-do list) the agent set during the running turn, as it
    /// stands now: pinned above the composer, and the sidebar row's "3/6".
    /// Nil between turns, and in a turn until the agent sets one.
    @Published private(set) var turnPlan: [ChatItem.PlanEntry]? {
        didSet {
            let progress = turnPlan.flatMap(PlanProgress.init)
            if progress != oldValue.flatMap(PlanProgress.init) { onPlanProgress?(progress) }
        }
    }
    /// The running turn's plan progress changed (nil: no plan, or the turn ended).
    var onPlanProgress: ((PlanProgress?) -> Void)?
    @Published private(set) var permission: PendingPermission? { didSet { reportWaiting() } }
    /// A question the agent is waiting on (AskUserQuestion, Codex's
    /// request_user_input, an MCP server's form or sign-in link).
    @Published private(set) var question: AgentQuestion? { didSet { reportWaiting() } }
    /// Waiting on the person (a question or a permission is up), or not —
    /// also called when what it waits for changes (`waitingFor`).
    var onWaitingChange: ((Bool) -> Void)?
    /// What it's waiting for, in the sidebar row's words; nil when not waiting.
    var waitingFor: String? {
        permission.map { WaitingFor.permission($0.title) } ?? question.map(WaitingFor.question)
            ?? signInHelp.map { _ in "you to sign in" }
    }
    /// What it asks, whole: the permission's request, the question's text (the sidebar card's box).
    var waitingAsk: String? {
        permission.map { WaitingFor.ask(permission: $0.title) } ?? question.map(\.message) ?? signInHelp?.title
    }
    /// Claude refused the sign-in on the last turn: what to say and do about it
    /// (a card over the composer), until the next message goes.
    @Published private(set) var signInHelp: ClaudeSignIn.Help? { didSet { reportWaiting() } }
    /// The Claude account this chat's folder is set to (nil: this Mac's).
    var claudeAccount: String?
    private var signIn: ClaudeSignIn {
        runsOnMac ? .mac(account: claudeAccount) : .sandbox(name: containerName, account: claudeAccount)
    }

    /// After a turn: did it end with Claude refusing the sign-in?
    private func noticeSignInRefusal() {
        guard agent == .claude, case .agentText(_, let said)? = items.last, ClaudeSignIn.isRefusal(said) else { return }
        signInHelp = signIn.help(refusal: said)
        Log.info(.sbx, "chat: Claude refused the sign-in (\(runsOnMac ? "on this Mac" : "in “\(containerName)”")): \(said)")
    }

    /// The last message, sent once more (after signing in). One that had files
    /// with it isn't: only their names are kept. Its text is returned, to finish by hand.
    func sendLastAgain() -> String? {
        guard case .user(_, let text, let attachments)? = items.last(where: { if case .user = $0 { true } else { false } })
        else { return nil }
        signInHelp = nil
        guard attachments.isEmpty else { return text }
        sendWhenReady(text: text, attachments: [])
        return nil
    }
    private var wasWaitingFor: String?, wasWaitingAsk: String?
    private func reportWaiting() {
        let now = waitingFor, ask = waitingAsk
        guard now != wasWaitingFor || ask != wasWaitingAsk else { return }
        wasWaitingFor = now
        wasWaitingAsk = ask
        onWaitingChange?(now != nil)
    }
    private var waitingQuestions: [AgentQuestion] = []
    /// The agent needs the person (a question or a permission): for a notification.
    var onNeedsInput: ((String) -> Void)?
    /// Permission requests that came in while one was already being asked:
    /// each gets its turn (an unanswered one would hang the agent's turn).
    private var waitingPermissions: [PendingPermission] = []
    @Published private(set) var modes: [Choice] = []
    @Published private(set) var currentMode: String?
    @Published private(set) var models: [Choice] = []
    @Published private(set) var currentModel: String?
    /// Context window fill and session cost, from `usage_update`.
    @Published private(set) var usage: Usage?
    /// What happened as the chat started, step by step: shown when it's slow
    /// to start or doesn't (`ChatStartDetailsView`), so a stuck start says
    /// where it's stuck and what sbx says, not just "Starting…".
    struct StartStep: Equatable, Identifiable, Sendable {
        let id = UUID()
        let at: Date
        let text: String
        var detail: String?
        var isError = false
    }
    @Published private(set) var startSteps: [StartStep] = []
    /// When the start being described began; whether it got as far as ready.
    private(set) var startBegan: Date?
    @Published private(set) var startedOnce = false

    /// A start this long says how it's going; a quick one shows nothing.
    static let slowStart: Duration = .seconds(8)
    /// It has been starting for `slowStart`.
    @Published private(set) var isSlowToStart = false
    private var slowStartTimer: Task<Void, Never>?

    private func timeStart() {
        slowStartTimer?.cancel()
        if isSlowToStart { isSlowToStart = false }
        guard phase == .starting else { return }
        slowStartTimer = Task { [weak self] in
            try? await Task.sleep(for: Self.slowStart)
            guard !Task.isCancelled, let self, self.phase == .starting else { return }
            self.isSlowToStart = true
        }
    }

    /// The start's steps are worth showing: it's slow, or it failed before it was ever ready.
    var showsStartDetails: Bool {
        switch phase {
        case .starting: isSlowToStart
        case .closed: !startedOnce && !startSteps.isEmpty
        case .ready, .running: false
        }
    }

    /// The start details' heading.
    var startTitle: String {
        if case .closed = phase { "\(title) didn’t start" } else { "\(title) is taking a while to start" }
    }

    private func step(_ text: String, detail: String? = nil, error: Bool = false) {
        guard startSteps.count < 80 else { return }
        startSteps.append(StartStep(at: .now, text: text, detail: detail, isError: error))
    }

    /// The steps as text, for Copy Details.
    var startDetails: String {
        let began = startBegan ?? startSteps.first?.at ?? .now
        let lines = startSteps.map { s in
            let t = String(format: "+%5.1fs", s.at.timeIntervalSince(began))
            return "\(t)  \(s.isError ? "✗ " : "")\(s.text)" + (s.detail.map { "\n         \($0)" } ?? "")
        }
        return (["\(title) in “\(containerName)” at \(workdir)"] + lines).joined(separator: "\n")
    }

    /// The model the agent last answered with (the adapter's `_claude/model`).
    private(set) var liveModel: String?
    /// The effort Claude is using, as the adapter says (its effort option).
    @Published private(set) var agentEffort: String?
    /// What Claude's defaults are here, as the adapter first said: the effort
    /// it chose itself (before the workspace's), and the model it picks for
    /// "Default" — so neither ever shows as just "Default".
    private(set) var defaultEffort: String?
    @Published private(set) var defaultModelTitle: String?
    /// The workspace's model and effort this agent was launched with (Claude).
    let launchModel: String?
    private(set) var launchEffort: String?
    /// Run once when the current turn ends (a model change waiting to relaunch).
    var afterTurn: (() -> Void)?
    /// Slash commands and skills the agent advertises (`available_commands_update`).
    struct Command: Equatable {
        let name: String
        let description: String
        let hint: String?

        /// What it takes and does, beside its name.
        var detail: String { [hint ?? "", description].filter { !$0.isEmpty }.joined(separator: " — ") }

        /// Those `query` (what follows the slash) finds, for completion: names
        /// it starts first, then ones it's in.
        static func matches(_ commands: [Command], query: String, limit: Int = 40) -> [Command] {
            let q = query.lowercased()
            func rank(_ c: Command) -> Int { c.name.lowercased().hasPrefix(q) ? 0 : 1 }
            return Array(commands.filter { q.isEmpty || $0.name.lowercased().contains(q) }
                .sorted { (rank($0), $0.name) < (rank($1), $1.name) }
                .prefix(limit))
        }
    }
    @Published private(set) var commands: [Command] = []
    /// Claude Code's guess at your next message, after a turn (the composer's
    /// placeholder, which Tab takes); gone once anything is sent.
    @Published private(set) var suggestedPrompt: String?
    /// Unrecognized `session/update` kinds seen (spike: what else the adapter sends).
    @Published private(set) var unknownUpdates: Set<String> = []
    /// Restarting the agent so it sees turns another app added (`.starting` meanwhile).
    @Published private(set) var isCatchingUp = false

    /// The items are being replaced wholesale — a resume replaying the
    /// history, a reload catching up — with `items` (the latest, which a
    /// `$items` subscriber gets before it's stored). Whatever shows the chat
    /// keeps what it showed and draws the result once the chat's started,
    /// instead of the transcript vanishing and filling back up.
    func isReplaying(_ items: [ChatItem]) -> Bool {
        if isCatchingUp { return true }
        if case .starting = phase, !items.isEmpty { return true }
        return false
    }
    var isReplaying: Bool { isReplaying(items) }

    /// This chat for pages (its transcript, Remote Control's devices).
    private(set) lazy var feed = ChatFeed(self)

    /// What you're working on here, above the chat bar.
    private(set) lazy var workingOn = WorkingOnNote(self)

    /// The agent's conversation id (the Claude session UUID) once known —
    /// persisted as the sidebar session's `transcriptID`.
    var onSessionID: ((String) -> Void)?
    /// Turn started (true) / finished (false), for the sidebar + header status.
    var onWorkingChange: ((Bool) -> Void)?
    /// The conversation is up (its history in), or a turn ended.
    var onSettled: (() -> Void)?
    /// Each prompt the user sends (the sidebar names sessions after them).
    var onPrompt: ((String) -> Void)?
    /// The agent stopped for good (not signed in, exited): why.
    var onClosed: ((String) -> Void)?
    /// A ready agent's process went away on its own (e.g. the Mac slept and its
    /// `sbx exec` connection died): relaunching would pick the conversation up.
    var onUnexpectedExit: (() -> Void)?
    /// Closed, but not for a reason a relaunch can't fix (no credentials, no
    /// ACP): the chat can offer Reconnect.
    private(set) var canReconnect = false
    /// Down, and a relaunch would bring it back.
    var needsReconnect: Bool { if case .closed = phase { canReconnect } else { false } }
    /// Relaunches it, resuming its conversation (the pane showing it does);
    /// false when no pane shows it.
    var onReconnect: (() -> Bool)?

    // MARK: Asked about this chat, not by its agent's turn

    /// Its agent wants a browser in a folder that hasn't allowed agents one:
    /// the folder's name while it's asked (`BrowserHub`).
    @Published private(set) var browserAsk: String?
    /// The answer (Allow Full Control: true).
    var onBrowserAnswer: ((Bool) -> Void)?
    /// Hosts its sandbox is waiting to reach, oldest first (`NetworkRequests`).
    @Published private(set) var networkRequests: [NetworkRequest] = []
    var onNetworkAnswer: ((NetworkRequest, NetworkAnswer) -> Void)?
    private var asks: Set<AnyCancellable> = []

    /// Follow `asking` (the folder's name while this chat's browser asks).
    func watchBrowserQuestion(_ asking: AnyPublisher<String?, Never>) {
        asking.removeDuplicates().sink { [weak self] in self?.browserAsk = $0 }.store(in: &asks)
    }

    /// Follow `requests` (this chat's sandbox's waiting requests).
    func watchNetworkRequests(_ requests: AnyPublisher<[NetworkRequest], Never>) {
        requests.removeDuplicates().sink { [weak self] in self?.networkRequests = $0 }.store(in: &asks)
    }

    /// The browser question's title and what allowing it means.
    func browserQuestion(folder: String) -> (title: String, detail: String) {
        ("\(agent.displayName) wants to use a browser. Let agents use browsers in “\(folder)”?",
         "It wants to open a page beside this chat. Agents here could go to any website, "
            + "click, type and run scripts, and act as you on sites you sign in to in that browser. It has its own cookies, "
            + "can’t reach this Mac’s other servers or your network, and you can take over at any time.")
    }

    /// The network question about the first of `requests`, naming the others.
    func networkQuestion(_ requests: [NetworkRequest]) -> (title: String, detail: String)? {
        guard let request = requests.first else { return nil }
        var detail = "“\(request.sandbox)” only lets through hosts a rule allows, so it was refused. "
            + "Allow it and the agent gets through the next time it tries."
        if requests.count > 1 {
            let others = requests.dropFirst().map(\.host)
            detail += " Also waiting: " + others.prefix(3).joined(separator: ", ") + (others.count > 3 ? "…" : "") + "."
        }
        return ("\(agent.displayName) wants to reach \(request.host)", detail)
    }

    let title: String
    /// Which agent's ACP entry point runs (`SbxCommand.acpAgents`).
    let agent: AgentKind
    /// Set when the chat can't work before it starts (e.g. no credentials for
    /// the agent): shown instead of launching anything.
    private let unavailable: String?
    private var resumeID: String?
    private let sbxProxyAuth: Bool
    /// Seconds from launch to ready, and whether it started from a warm spare.
    private(set) var readyAfter: TimeInterval?
    private(set) var startedWarm = false
    /// What its processes carry in their environment, to reap them by (a
    /// claimed spare's tag, which isn't the session's own).
    var processMatch: String { tag.pairs[1] }
    /// Tags the agent's processes for reaping (a claimed spare brings its own).
    private var tag: SbxCommand.ProcessTag
    /// The session's own id (`tag` is a warm spare's once one is claimed).
    let ownSessionID: UUID
    /// The session its processes say they're for (`SANDSHELL_SESSION`): a
    /// claimed warm spare's, which isn't `ownSessionID`.
    var processSessionID: UUID { tag.session }
    /// A message came back unsent (its text is in `ComposerDrafts`).
    var onUnsent: (() -> Void)?
    /// What's typed and not sent, and who typed it last (`setDraft`): one for
    /// the window and every device showing the chat.
    private(set) var draft: ChatDraftText
    /// The draft, a moment after it changed.
    let draftChanged = PassthroughSubject<ChatDraftText, Never>()
    private var draftAnnouncement: Task<Void, Never>?
    /// A fresh launch tag for a relaunch, so a reap of the last launch can't reach it.
    private func newLaunchTag() { tag = SbxCommand.ProcessTag(session: ownSessionID) }
    let containerName: String
    /// Host path of the session's working directory (mounted at the same path).
    let workdir: String
    private let home: String
    private var connection: ACPConnection?
    private(set) var sessionID: String?
    private var pumpTask: Task<Void, Never>?
    /// The model list came as ACP's older `models` field (Gemini CLI), which is
    /// switched with `session/set_model` rather than a config option.
    private var modelViaSetModel = false
    /// Last `sandshell: …` line our launch script wrote to stderr — the reason
    /// to show when the agent exits before it ever answered.
    private var launchError: String?

    /// Run this instead of the agent in a sandbox (DEBUG: the fake ACP agent
    /// Remote Control's checks drive). Nothing is warmed or reaped for it.
    var launchOverride: (executable: String, arguments: [String])?

    /// The Mac runner: the agent runs as this process on this Mac, in the
    /// chat's folder, not through `sbx exec` (`MacAgent`). Nothing is warmed,
    /// held or reaped through sbx for it; ending it ends its process group.
    var macLaunch: MacAgent.Launch?
    var runsOnMac: Bool { macLaunch != nil }

    /// Chats' agents keep running while Sandshell is away (quit, a window
    /// closed, a crash): a turn in progress finishes, and the next launch
    /// takes the chat up where it is (`sandshell-hold` in Sandshell's kits).
    /// Settings ▸ General; on unless turned off.
    static var keepsRunning: Bool {
        UserDefaults.standard.object(forKey: keepsRunningKey) as? Bool ?? true
    }
    static let keepsRunningKey = "keepChatsRunning"

    /// Where `sandshell-notify` in the sandbox leaves notifications for this
    /// workspace (as the sandbox sees it); set before `start`.
    var notifyDir: String?

    /// How this chat's agent runs (held, reattaching to this conversation's).
    private var hold: SbxCommand.Hold {
        guard launchOverride == nil, macLaunch == nil, Self.keepsRunning, SbxCommand.kitEntryPoints[agent] != nil else { return .off }
        return .on(attach: resumeID)
    }
    /// The agent runs under the kit's supervisor (it said so): leaving it
    /// running is up to `detach`.
    private(set) var isHeld = false
    /// This launch took up an agent an earlier one left running.
    private(set) var reattached = false
    /// That agent was in a turn when this launch took it up, and still is:
    /// the turn isn't this launch's (`_sandshell/turnEnded` ends it).
    private var heldTurn = false

    /// `close()` ran: nothing may start the agent again (a pending catch-up).
    private var isClosed = false

    /// Following the transcript for turns another app writes (Claude only).
    private var follower: Task<Void, Never>?
    /// `!` / `&` commands running, by card id: ended with the chat.
    private var runningCommands: [String: Process] = [:]
    private var followURL: URL?
    private var followOffset: UInt64 = 0
    /// Our own turn just ended; its last lines are still landing in the file.
    private var ownTurnEnded: Date?
    private var sawOwnTurn = false
    /// Another app added turns the agent hasn't loaded: reload before sending.
    private var agentIsBehind = false
    /// The other app's turn state, and when it last wrote.
    private var otherWriterWorking = false
    private var otherWriterLastWrite: Date?
    /// The transcript's last items came from another app (one "Continued in" notice per run).
    private var inExternalRun = false
    /// Another live writer of this conversation, from Claude Code's session
    /// registry (nil: none, or no registry to read).
    @Published private(set) var otherWriter: ClaudeSessionRegistry.Entry?
    /// The registry could be read at all (else fall back to the transcript's word).
    private var registryReadable = false
    /// Where to read the registry from (self-tests point it at a scratch copy).
    var registryHome: String?
    /// Called when another app that was mid-turn here finishes (or quits).
    var onOtherAppIdle: (() -> Void)?
    /// Wakes the follower as soon as the transcript changes on disk.
    private var fileWatch: DispatchSourceFileSystemObject?
    private var followFileID: UInt64?
    private var tickScheduled = false

    init(title: String, agent: AgentKind = .claude, containerName: String, workdir: String, home: String,
         resumeID: String? = nil, sbxProxyAuth: Bool = false, sessionID: UUID = UUID(),
         unavailable: String? = nil, model: String? = nil, effort: String? = nil, designBoard: String? = nil) {
        self.designBoard = designBoard
        self.launchModel = model
        self.launchEffort = effort
        self.title = title
        self.agent = agent
        self.unavailable = unavailable
        self.tag = SbxCommand.ProcessTag(session: sessionID)
        self.ownSessionID = sessionID
        self.draft = ChatDraftText(text: ComposerDrafts.typed(for: sessionID), by: ChatDraftText.mac)
        self.sbxProxyAuth = sbxProxyAuth
        self.resumeID = resumeID
        self.containerName = containerName
        self.workdir = workdir
        self.home = home
    }

    // MARK: Lifecycle

    func start() {
        guard !isClosed else { return }
        launchError = nil
        startBegan = .now
        startSteps = []
        startedOnce = false
        timeStart()
        stopped = false   // a reload after a stopped turn replays every reply
        if let unavailable {
            notice(unavailable, isError: true)
            phase = .closed("\(title) can’t start — see above.")
            return
        }
        guard let args = launchOverride?.arguments
                ?? SbxCommand.acpArguments(agent: agent, containerName: containerName, workdir: workdir,
                                           home: home, sbxProxyAuth: sbxProxyAuth, tag: tag,
                                           claudeModel: agent == .claude ? launchModel : nil, hold: hold,
                                           notifyDir: notifyDir)
        else {
            phase = .closed("\(title) can’t run as a chat (no ACP support).")
            return
        }
        // A warm spare for the same sandbox, folder and settings, if one's ready
        // — for new conversations only: a spare started before another app
        // wrote to a conversation can load a stale copy of it.
        let spare = resumeID == nil && launchOverride == nil && macLaunch == nil ? ACPSparePool.shared.claim(args) : nil
        let conn: ACPConnection
        if let mac = macLaunch {
            step("Starting \(agent.rawValue) on this Mac", detail: ([mac.executable] + mac.arguments).joined(separator: " "))
        } else if spare != nil {
            step("Took the warm \(agent.rawValue) agent already running in “\(containerName)”")
        } else {
            step("Launching \(agent.rawValue) in “\(containerName)” with sbx exec",
                 detail: "sbx " + args.prefix(4).joined(separator: " ") + (args.count > 4 ? " …" : ""))
        }
        if let mac = macLaunch {
            conn = ACPConnection(executable: mac.executable, arguments: mac.arguments,
                                 environment: mac.environment, directory: mac.directory)
            do { try conn.start() } catch {
                phase = .closed("Couldn’t start \(agent.displayName) on this Mac: \(error.localizedDescription)")
                return
            }
        } else if let spare {
            conn = spare.connection
            tag = spare.tag
        } else {
            conn = ACPConnection(executable: launchOverride?.executable ?? PathFixer.sbxPath(), arguments: args)
            do { try conn.start() } catch {
                phase = .closed("Couldn’t launch sbx: \(error.localizedDescription)")
                return
            }
        }
        connection = conn
        if runsOnMac {
            Log.info(.sbx, "chat: launched \(agent.rawValue) ACP agent on this Mac at \(workdir)")
        } else {
            let auth = agent == .claude ? (sbxProxyAuth ? "sbx proxy" : "~/.claude credentials") : "sbx proxy"
            Log.info(.sbx, "chat: launched \(agent.rawValue) ACP agent in “\(containerName)” at \(workdir) (auth: \(auth))")
        }
        let launchedAt = Date.now
        isHeld = false; reattached = false; heldTurn = false
        // An agent that never answers (its sandbox restarted under it, say)
        // would leave the chat "Starting…" forever: give up on it, so the
        // pane offers Reconnect.
        // On the Mac there's no `sbx exec` to get stuck on the way in.
        launchSeen = runsOnMac
        // It runs Sandshell's wrapper itself (in a sandbox the kit's launcher says so).
        if runsOnMac, agent == .claude { hasExtras = true }
        Task { [weak self, weak conn] in
            var waited = 0
            while waited < 4 * 60 {
                try? await Task.sleep(for: .seconds(10))
                waited += 10
                guard let self, let conn, self.connection === conn, self.phase == .starting else { return }
                // Nothing from inside the sandbox yet: ask sbx what it sees.
                if waited == 20, !self.launchSeen { Task { await self.checkSandbox() } }
                // Not even the launch script's first line: `sbx exec` never got
                // in (seen right after a sandbox's kit setup). Try once more.
                if waited == 50, !self.launchSeen, self.stuckLaunchRetries == 0 {
                    self.stuckLaunchRetries += 1
                    Log.error(.sbx, "chat: sbx exec into “\(self.containerName)” hasn't started; launching again")
                    self.step("sbx exec hasn’t got into “\(self.containerName)” after 50 s: launching again", error: true)
                    self.pumpTask?.cancel()
                    self.connection = nil
                    conn.terminate()
                    let container = self.containerName, match = self.tag.pairs[1]
                    // The relaunch gets its own launch tag, so this reap can't reach it.
                    self.newLaunchTag()
                    await SbxClient.reapSessionProcessesAndWait(container: container, match: match)
                    self.start()
                    return
                }
            }
            guard let self, let conn, self.connection === conn, self.phase == .starting else { return }
            Log.error(.sbx, "chat: \(self.agent.rawValue) agent didn't answer; giving up on it")
            self.step("No answer from the agent in \(waited / 60) minutes: giving up", error: true)
            self.launchError = "The agent didn’t start (no answer in \(waited / 60) minutes)."
            conn.terminate()
        }
        pumpTask = Task { [weak self] in
            for await event in conn.incoming { self?.handle(event) }
        }
        Task {
            do {
                if spare == nil {
                    step("Waiting for the agent to answer (initialize)")
                    _ = try await conn.request("initialize", Self.initializeParams)
                    step("The agent answered")
                }
                step(resumeID == nil ? "Starting a new conversation" : "Opening the conversation")
                let result = try await openSession(conn)
                step("The conversation is open")
                applyModes(result["modes"])
                // A new conversation on this Mac says where it runs, for your first few.
                if runsOnMac, sessionID != resumeID, Self.takeMacIntro() { notice(Self.macIntro(folder: workdir), isError: false) }
                // New conversations start in Auto where the agent offers it;
                // a resumed one keeps the mode it was in, a Mac one Claude's own.
                if Self.startsInAuto(modes: modes.map(\.id), current: currentMode, onMac: runsOnMac,
                                     taken: reattached || sessionID == resumeID),
                   let sid = sessionID {
                    do {
                        _ = try await conn.request("session/set_mode", ["sessionId": .string(sid), "modeId": "auto"])
                        currentMode = "auto"
                    } catch {
                        Log.info(.sbx, "chat: couldn't start in Auto mode: \(error.localizedDescription)")
                    }
                }
                applyModels(result["models"])
                applyConfig(result["configOptions"])
                // Before the workspace's own: what Claude picks by itself.
                if defaultEffort == nil { defaultEffort = agentEffort }
                // An agent taken up as it was keeps its model and effort.
                if !reattached { await applyRememberedCodexModel() }
                // The workspace's effort, like a terminal's `--effort` (Claude).
                if !reattached, agent == .claude, let effort = launchEffort, let sid = sessionID {
                    do {
                        let r = try await conn.request("session/set_config_option", [
                            "sessionId": .string(sid), "configId": "effort", "value": .string(effort)])
                        applyConfig(r["configOptions"])
                    } catch {
                        Log.info(.sbx, "chat: couldn't set effort \(effort): \(error.localizedDescription)")
                    }
                }
                // Closed (or relaunched) while it was starting: it isn't ours any more.
                guard !isClosed, connection === conn else { conn.terminate(); return }
                // Died during the optional requests above (they only log): the
                // exit path says so; a waiting message stays queued for a reconnect.
                if case .closed = phase { return }
                guard conn.isRunning else { return }
                if catchUpMissedTurn() { return }
                if let sid = sessionID { onSessionID?(sid) }
                readyAfter = Date.now.timeIntervalSince(launchedAt)
                startedWarm = spare != nil
                Log.info(.sbx, String(format: "chat: %@ ready %.1fs after launch%@", agent.rawValue,
                                      Date.now.timeIntervalSince(launchedAt), spare != nil ? " (warm)" : ""))
                if reattached { Log.info(.sbx, "chat: took up \(agent.rawValue) agent left running\(heldTurn ? ", mid-turn" : "")") }
                step(String(format: "Ready (%.1f s)", Date.now.timeIntervalSince(launchedAt)))
                startedOnce = true
                // Its turn ending sends what's queued (`phase`).
                phase = heldTurn ? .running : .ready
                warmSpare()
                startFollowing()
                // Who it's signed in as (the composer's chooser says).
                Task { await self.refreshAccount() }
                if !heldTurn, let (text, attachments) = queue.takeAll() {
                    send(text: text, attachments: attachments)
                }
            } catch {
                guard !isClosed, connection === conn else { return }
                if Self.isAuthRequired(error), let help = Self.credentialHelp(for: agent) {
                    notice(help, isError: true)
                    phase = .closed("\(title) isn’t signed in — see above.")
                } else if case .closed = phase {
                    // The process already exited and said why.
                } else {
                    canReconnect = true
                    phase = .closed("Agent failed to start: \(launchError ?? error.localizedDescription)")
                }
                step("It didn’t start", detail: launchError ?? error.localizedDescription, error: true)
                connection?.terminate()
            }
        }
    }

    /// The launch has said nothing from inside the sandbox: what does sbx see?
    /// Whether it lists the sandbox running, and whether a plain `sbx exec`
    /// gets in (one that doesn't is a sandbox not letting new sessions in).
    private func checkSandbox() async {
        step("Nothing from inside “\(containerName)” yet: asking sbx")
        do {
            let boxes = try await SbxClient.shared.list()
            if let box = boxes.first(where: { $0.name == containerName }) {
                step("sbx ls: “\(containerName)” is \(box.status)", error: !box.isRunning)
            } else {
                step("sbx ls doesn’t list “\(containerName)”", error: true)
            }
        } catch {
            step("sbx ls failed", detail: error.localizedDescription, error: true)
            return
        }
        guard phase == .starting, !launchSeen else { return }
        let began = Date.now
        if await SbxClient.shared.exec(inSandbox: containerName, script: "echo ok") != nil {
            step(String(format: "A plain sbx exec into “%@” got in (%.1f s)", containerName, Date.now.timeIntervalSince(began)))
        } else {
            step("A plain sbx exec into “\(containerName)” didn’t get in either (20 s)",
                 detail: "The sandbox isn’t letting new sessions in. Restart it from the sandbox menu (Restart), or run sbx stop \(containerName), then Reconnect.",
                 error: true)
        }
    }

    /// ACP's "authentication required" error (the agent has no usable credential).
    static func isAuthRequired(_ error: Error) -> Bool {
        guard let rpc = error as? ACPConnection.RPCError else { return false }
        return rpc.code == -32000 || rpc.message.localizedCaseInsensitiveContains("authentication required")
    }

    /// A prompt failure that means the provider refused the (missing or placeholder) credential.
    static func isCredentialRejection(_ message: String) -> Bool {
        ["API key not valid", "API_KEY_INVALID", "invalid_api_key", "Incorrect API key", "401 Unauthorized"]
            .contains { message.localizedCaseInsensitiveContains($0) }
    }

    /// The sbx secret service an agent's API traffic is authenticated with
    /// (sbx's proxy injects the real credential; nothing secret enters the sandbox).
    static func credentialService(for agent: AgentKind) -> String? {
        switch agent {
        case .claude: "anthropic"
        case .codex: "openai"
        case .gemini: "google"
        default: nil
        }
    }

    /// What to tell the user when an agent has no credential: how to give sbx one.
    static func credentialHelp(for agent: AgentKind) -> String? {
        let rebuild = " A sandbox picks up a new credential when it’s created, so then rebuild this agent’s sandbox "
            + "(Settings ▸ Sandboxes ▸ Rebuild) and restart the chat."
        return switch agent {
        case .claude:
            "Claude isn’t signed in for this sandbox. Sign in to Claude Code on this Mac, or run "
                + "`sbx secret set anthropic` in Terminal and paste an Anthropic API key (from the Claude Console)."
                + rebuild
        case .codex:
            "Codex has no OpenAI credential for this sandbox. Run `sbx secret set openai --oauth` in Terminal "
                + "to sign in with ChatGPT, or `sbx secret set openai` to store an API key." + rebuild
        case .gemini:
            "Gemini has no Google credential for this sandbox. Run `sbx secret set google` in Terminal "
                + "and paste a Gemini API key (aistudio.google.com/apikey)." + rebuild
        default:
            nil
        }
    }

    /// Resume the prior conversation when there is one (`session/load` replays
    /// it as updates), else start fresh.
    private func openSession(_ conn: ACPConnection) async throws -> JSONValue {
        // Claude: ask for its prompt suggestions too (other agents get no `_meta`).
        func params(_ base: [String: JSONValue]) -> JSONValue {
            .object(agent == .claude ? base.merging(["_meta": claudeMeta]) { $1 } : base)
        }
        if let resumeID {
            do {
                let result = try await conn.request("session/load", params([
                    "sessionId": .string(resumeID), "cwd": .string(workdir), "mcpServers": []]))
                sessionID = resumeID
                return result
            } catch {
                Log.info(.sbx, "chat: session/load \(resumeID) failed (\(error.localizedDescription)); starting fresh")
                notice("Couldn’t restore the earlier conversation — started a new one.", isError: false)
            }
        }
        let result = try await conn.request("session/new", params(["cwd": .string(workdir), "mcpServers": []]))
        sessionID = result["sessionId"]?.string
        return result
    }

    /// Claude Code's prompt suggestions (a predicted next message after each
    /// turn but the first): the adapter drops the SDK's `prompt_suggestion`
    /// messages, so ask for them and for those raw messages, which it then
    /// forwards as `_claude/sdkMessage` notifications. And Sandshell's plugin,
    /// which the sandshell-claude kit builds in (its skills: Canvas) — loaded
    /// for the chat alone, not put in your ~/.claude. And the plugins other
    /// kits bring (`SbxCommand.kitPlugins`): Claude passes over one its
    /// sandbox doesn't have.
    static let claudeSessionMeta: JSONValue = claudeSessionMeta(plugins: [sandshellPluginPath] + SbxCommand.kitPlugins)

    /// The same, with the plugins at these paths (on the Mac: the bundled kit's).
    static func claudeSessionMeta(plugins: [String]) -> JSONValue {
        [
            "claudeCode": [
                "options": ["promptSuggestions": true,
                            "plugins": .array(plugins.map { ["type": "local", "path": .string($0)] })],
                "emitRawSDKMessages": [["type": "prompt_suggestion"]],
            ],
        ]
    }

    /// A design session's board (its folder, as the agent sees it).
    let designBoard: String?

    /// This chat's `_meta`: a design session's also tells the agent where its
    /// board is (appended to Claude Code's system prompt).
    var claudeMeta: JSONValue {
        let base = runsOnMac ? Self.claudeSessionMeta(plugins: [MacAgent.claudePluginPath ?? Self.sandshellPluginPath])
            : Self.claudeSessionMeta
        guard let designBoard, case .object(var meta) = base else { return base }
        meta["systemPrompt"] = ["append": .string(Self.designInstructions(board: designBoard))]
        return .object(meta)
    }

    /// Told to the agent with the next message, once (not shown in the transcript).
    private var pendingBoardNotice: String?

    /// `&`'s folder: the session's, on the Mac (nil: `&` isn't offered here).
    var macFolder: String?
    /// What your `!` and `&` commands printed, for the agent with your next message.
    private var commandContext: [String] = []
    /// Where `!` and `&` commands are recorded (tests: a temp file).
    var commandLog = CommandLog.shared

    /// A board was added while this chat runs: its launch instructions can't change.
    func noteBoard(_ board: String) { pendingBoardNotice = Self.boardNotice(board: board) }

    /// The board this chat put designs on last, by name: files it wrote under
    /// `.sandshell/canvas/<board>/`, or `canvas://<board>/` links in its replies.
    /// A chat with no board of its own still makes one when asked for a design.
    var lastBoardName: String? { Self.lastBoardName(in: items) }

    nonisolated static func lastBoardName(in items: [ChatItem]) -> String? {
        for item in items.reversed() {
            let names: [String]
            switch item {
            case .fileChanges(_, let paths, let restored): names = restored ? [] : paths.compactMap(CanvasBoard.boardName(inPath:))
            case .tool(let call) where call.status != "failed": names = call.diffs.compactMap { CanvasBoard.boardName(inPath: $0.path) }
            case .agentText(_, let text): names = CanvasBoard.linkedBoardNames(in: text)
            default: names = []
            }
            if let last = names.last { return last }
        }
        return nil
    }

    /// Every board this chat drew on, by name: ones it wrote files in, and ones
    /// its last reply links to.
    var drawnBoardNames: [String] { Self.drawnBoardNames(in: items) }

    nonisolated static func drawnBoardNames(in items: [ChatItem]) -> [String] {
        let lastPrompt = items.lastIndex { if case .user = $0 { true } else { false } } ?? 0
        var names: [String] = []
        for (i, item) in items.enumerated() {
            switch item {
            case .fileChanges(_, let paths, let restored) where !restored: names += paths.compactMap(CanvasBoard.boardName(inPath:))
            case .tool(let call) where call.status != "failed": names += call.diffs.compactMap { CanvasBoard.boardName(inPath: $0.path) }
            case .agentText(_, let text) where i > lastPrompt: names += CanvasBoard.linkedBoardNames(in: text)
            default: break
            }
        }
        var seen = Set<String>()
        return names.filter { seen.insert($0).inserted }
    }

    /// The files the last turn changed, but for its canvases' own.
    var filesChangedLastTurn: Set<String> { Self.filesChangedLastTurn(in: items) }

    nonisolated static func filesChangedLastTurn(in items: [ChatItem]) -> Set<String> {
        let start = items.lastIndex { if case .user = $0 { true } else { false } } ?? items.startIndex
        // What the turn's checkpoint says (none, once undone), else its edits.
        var checkpoint: Set<String>?, edits = Set<String>()
        for item in items[start...] {
            switch item {
            case .fileChanges(_, let changed, let restored): checkpoint = (checkpoint ?? []).union(restored ? [] : changed)
            case .tool(let call) where call.status != "failed": edits.formUnion(call.diffs.map(\.path))
            default: break
            }
        }
        return (checkpoint ?? edits).filter { CanvasBoard.boardName(inPath: $0) == nil }
    }

    static func boardNotice(board: String) -> String {
        """
        [Sandshell: this session now has a Canvas board at \(board), shown beside this chat and reloading \
        as you write. When asked for a design, put it there, a page per question and a design per option: \
        board.json is {"title": "…", "pages": [{"id": "…", "title": "…", "designs": [{"id": "…", "title": "…", \
        "file": "screen.html", "width": 390, "height": 844}]}]} (a design of several screens has "screens": \
        [{"id", "title", "file"}]), with one HTML file per screen in that folder; link what you made in your reply \
        as [title](canvas://<board folder>/<page, design or screen id>); the sandshell:canvas skill has the rest.]
        """
    }

    static func designInstructions(board: String) -> String {
        """
        This is a Sandshell design session. Its Canvas board is \(board) (board.json and an HTML file per \
        screen there), and Sandshell shows it beside this chat, a page at a time, reloading as you write. Put \
        every design you make here on that board, following the sandshell:canvas skill: a page per question, \
        a design per option (A, B, C to compare), its states or steps as screens; keep the board's title \
        fitting what it's become. Link what you make in your replies, [A · title](canvas://<board folder>/<id>), \
        so the user can click to see it.
        """
    }

    /// Where the sandshell-claude kit puts Sandshell's Claude Code plugin.
    nonisolated static let sandshellPluginPath = "/opt/sandshell/plugin"

    /// The suggestion in a forwarded SDK message, if that's what it is.
    static func promptSuggestion(inSDKMessage params: JSONValue) -> String? {
        guard let message = params["message"], message["type"]?.string == "prompt_suggestion",
              let text = message["suggestion"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        return text
    }

    /// We declare two of the JetBrains AIR extensions the Claude adapter
    /// implements: background-task updates (to list and stop them) and per-turn
    /// file-change reports (which also turn on Claude Code's file checkpoints,
    /// what Undo rewinds to). Other agents ignore the `_meta`.
    static let initializeParams: JSONValue = [
        "protocolVersion": 1,
        "clientCapabilities": [
            "fs": ["readTextFile": false, "writeTextFile": false], "terminal": false,
            // Questions from the agent: forms (AskUserQuestion, Codex's
            // request_user_input, MCP forms) and links (an MCP server's sign-in).
            "elicitation": ["form": [:], "url": [:]],
            // recommendedValue: the Claude adapter reports (and applies) the
            // model and effort Claude actually uses, never "default".
            "_meta": ["jetbrains": ["air": ["version": 1, "capabilities": ["asyncTasks", "agentFileChangeReport", "recommendedValue"]]]],
        ],
    ]

    /// Told at the top of your first few new conversations on this Mac.
    static func macIntro(folder: String) -> String {
        "This chat runs on this Mac, not in a sandbox: as you, in \(folder.tildeAbbreviated), with your own ~/.claude. "
            + "It can open and change anything you can, so it asks before edits and commands."
    }

    /// How many new Mac conversations get `macIntro`.
    static let macIntroLimit = 5
    /// Where the count is kept (tests: a suite of their own).
    static var macIntroDefaults: UserDefaults = .standard
    private static let macIntroKey = "macChatIntrosShown"

    /// Whether this new Mac conversation gets the intro (counting it if so).
    static func takeMacIntro() -> Bool {
        let shown = macIntroDefaults.integer(forKey: macIntroKey)
        guard shown < macIntroLimit else { return false }
        macIntroDefaults.set(shown + 1, forKey: macIntroKey)
        return true
    }

    /// Whether a conversation that just opened is switched to Auto: a new
    /// one in a sandbox, where the agent offers it (the sandbox is its fence).
    /// On this Mac nothing fences it in, so it keeps the mode Claude starts in
    /// (Ask, or what your own settings say); one taken up keeps its mode.
    nonisolated static func startsInAuto(modes: [String], current: String?, onMac: Bool, taken: Bool) -> Bool {
        !onMac && !taken && modes.contains("auto") && current != "auto"
    }

    /// How to ask Claude one thing apart from the conversation (`WorkingOn`):
    /// where this chat runs, signed in as it is. Nil when there's no Claude to ask.
    func sideQuestion(instructions: String) -> MacAgent.Launch? {
        guard agent == .claude, launchOverride == nil, unavailable == nil, signInHelp == nil, !isClosed else { return nil }
        let directory = URL.temporaryDirectory.path(percentEncoded: false)
        guard let mac = macLaunch else {
            return .init(executable: PathFixer.sbxPath(),
                         arguments: SbxCommand.askArguments(containerName: containerName, home: home, sbxProxyAuth: sbxProxyAuth,
                                                            instructions: instructions),
                         environment: ProcessInfo.processInfo.environment, directory: directory)
        }
        guard let claude = mac.environment["CLAUDE_CODE_EXECUTABLE"] else { return nil }
        return .init(executable: claude, arguments: SbxCommand.askOptions(instructions), environment: mac.environment, directory: directory)
    }

    /// Have the next chat like this one start warm.
    private func warmSpare() {
        guard launchOverride == nil, macLaunch == nil else { return }
        let spareTag = SbxCommand.ProcessTag(session: UUID())
        // Held like a new chat's (no conversation to attach to), so it claims it.
        let spareHold: SbxCommand.Hold = hold == .off ? .off : .on(attach: nil)
        guard !isClosed, let args = SbxCommand.acpArguments(
            agent: agent, containerName: containerName, workdir: workdir, home: home,
            sbxProxyAuth: sbxProxyAuth, tag: spareTag, claudeModel: agent == .claude ? launchModel : nil,
            hold: spareHold, notifyDir: notifyDir) else { return }
        ACPSparePool.shared.warm(args, tag: spareTag, container: containerName)
    }

    /// Let go of the chat but leave its agent running, if it's held (quitting,
    /// the window closing): a turn in progress finishes in the sandbox, and
    /// the next launch takes it up. Otherwise the same as `close`. True when
    /// it left a turn running.
    @discardableResult
    func detach() -> Bool {
        guard isHeld, connection != nil else { close(); return false }
        let running = phase == .running
        Log.info(.sbx, "chat: leaving \(agent.rawValue) agent for \(sessionID ?? "?") running\(running ? " mid-turn" : "")")
        shutDown(reap: false)
        return running
    }

    func close() { shutDown(reap: true) }

    private func shutDown(reap: Bool) {
        isClosed = true
        workingOn.stop()
        SbxClient.launchSettled(ownSessionID)
        // Nothing it does from here on is news to anyone (a send or a start
        // still finishing would otherwise report "finished" or "stopped").
        onSessionID = nil; onWorkingChange = nil; onSettled = nil; onPrompt = nil
        onClosed = nil; onUnexpectedExit = nil; onOtherAppIdle = nil; onNeedsInput = nil; onWaitingChange = nil
        queue = PromptQueue()
        stopFollowing()
        // `!` and `&` commands still running go with their chat (`& npm run dev`
        // kept running after the window, and the app, had closed).
        for process in runningCommands.values where process.isRunning { process.terminate() }
        runningCommands = [:]
        pumpTask?.cancel()
        let wasRunning = connection != nil
        connection?.terminate()
        connection = nil
        // The adapter exits on stdin EOF; reap anyway (its claude child, tools).
        if reap, wasRunning, launchOverride == nil, macLaunch == nil { SbxClient.reapSessionProcesses(container: containerName, match: tag.pairs[1]) }
    }

    // MARK: User actions

    /// Small copies of the images sent with each message (by its item's id,
    /// then the attachment's place), for the transcript to show: the message
    /// itself keeps only their names.
    private(set) var sentPictures: [String: [Int: Data]] = [:]
    /// The same for messages replayed as the chat opened, whole: a long
    /// conversation has many, so each is made small when a page first shows it.
    private var replayedPictures: [String: [Int: ChatAttachment]] = [:]

    private func keepPictures(of attachments: [ChatAttachment], for message: UUID) {
        var pictures: [Int: Data] = [:]
        for (i, attachment) in attachments.enumerated() {
            if let picture = ImageThumbnail.png(attachment) { pictures[i] = picture }
        }
        if !pictures.isEmpty { sentPictures[ChatItem.user(id: message, text: "", attachments: []).id] = pictures }
    }

    /// An image a page asks for: one sent with a message, or one in the items.
    func image(item: String, index: Int) -> Data? {
        if let small = sentPictures[item]?[index] { return small }
        if let whole = replayedPictures[item]?.removeValue(forKey: index), let small = ImageThumbnail.png(whole) {
            sentPictures[item, default: [:]][index] = small
            return small
        }
        return RemoteWire.image(in: items, item: item, index: index)
    }

    /// More of the message of yours at the end of the items: one replayed as
    /// the chat opens, or sent from another app.
    private func addToLastMessage(text: String, pictures: [ChatAttachment]) {
        guard case .user(let id, let said, var names)? = items.last, let item = items.last?.id else { return }
        for picture in pictures {
            replayedPictures[item, default: [:]][names.count] = picture
            names.append(picture.displayName)
        }
        items[items.count - 1] = .user(id: id, text: said + text, attachments: names)
    }

    func send(text: String, attachments: [ChatAttachment]) {
        guard phase == .ready, let conn = connection, let sid = sessionID else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { return }
        if agentIsBehind {
            // The agent loaded the conversation before another app added to it:
            // reload so the reply sees those turns (and the transcript stays one line).
            catchUp(thenSend: (text, attachments))
            return
        }
        inExternalRun = false
        suggestedPrompt = nil
        signInHelp = nil
        sawOwnTurn = true   // however short the turn, the follower skips past it
        let messageID = UUID()
        keepPictures(of: attachments, for: messageID)
        items.append(.user(id: messageID, text: trimmed, attachments: attachments.map(\.displayName)))
        if !trimmed.isEmpty, !retryingTurn { onPrompt?(trimmed) }
        stopped = false

        // What your own commands printed since the last message goes with this one.
        let context = commandContext.isEmpty ? nil : commandContext.joined(separator: "\n\n")
        commandContext = []
        let preface = [pendingBoardNotice, context].compactMap { $0 }.joined(separator: "\n\n")
        let blocks = Self.promptBlocks(trimmed, attachments, notice: preface.isEmpty ? nil : preface)
        pendingBoardNotice = nil
        phase = .running
        var params: JSONValue = ["sessionId": .string(sid), "prompt": .array(blocks)]
        if agent == .claude {
            // Ask for the turn's file-change report, keyed by our own id.
            let turn = "t" + UUID().uuidString.replacing("-", with: "").lowercased()
            turns[turn] = Turn(id: turn, prompt: trimmed,
                               transcriptOffset: transcriptURL.map(ClaudeTranscriptTail.fileSize) ?? 0)
            params = ["sessionId": .string(sid), "prompt": .array(blocks),
                      "_meta": ["jetbrains": ["air": ["version": 1,
                                "agentFileChangeReportRequest": ["version": 1, "requestId": .string(turn)]]]]]
        }
        Task {
            do {
                let result = try await conn.request("session/prompt", params)
                // Codex on a model this sign-in can't use: try the next one.
                if case .agentText(let id, let said)? = items.last, codexRetries < 4,
                   let next = codexFallbackModel(after: said), !isClosed, connection === conn {
                    codexRetries += 1
                    let refused = currentModel.map(Self.modelBase) ?? "That model"
                    // Switch first: if that fails, the refusal and the prompt stay as they are.
                    if await switchModel(next), !isClosed, connection === conn {
                        items.removeAll { $0.id == ChatItem.agentText(id: id, text: "").id }
                        if case .user? = items.last { items.removeLast() }
                        var run = codexNotice ?? (UUID(), [])
                        run.refused.append(refused)
                        codexNotice = run
                        let names = run.refused.formatted()
                        upsert(.notice(id: run.id, text: "\(names) \(run.refused.count == 1 ? "isn’t" : "aren’t") available "
                                       + "with a ChatGPT sign-in — using \(Self.modelBase(next)).", isError: false))
                        UserDefaults.standard.set(next, forKey: Self.codexModelKey)
                        retryingTurn = true
                        phase = .ready
                        send(text: text, attachments: attachments)
                        retryingTurn = false
                        return
                    }
                }
                codexRetries = 0
                codexNotice = nil
                if let reason = result["stopReason"]?.string, reason != "end_turn" {
                    noticeStopped(reason)
                }
            } catch {
                // Nothing came back, so it may never have got there: back in the field.
                if case .user? = items.last {
                    ComposerDrafts.putBack(trimmed, for: ownSessionID)
                    reloadDraft()
                    onUnsent?()
                }
                guard !isClosed, connection === conn else { return }
                // The agent often streams the same failure as its reply first
                // ("Failed to refresh…" then "Internal error: Failed to refresh…");
                // only add the notice when it says something new.
                let message = error.localizedDescription
                if agent != .claude, Self.isAuthRequired(error) || Self.isCredentialRejection(message),
                   let help = Self.credentialHelp(for: agent) {
                    // e.g. Gemini's raw 400 "API key not valid" JSON: say how to fix it.
                    notice(help, isError: true)
                } else if case .agentText(_, let said)? = items.last,
                   message.hasSuffix(said.trimmingCharacters(in: .whitespacesAndNewlines)) {
                    // already shown as the reply
                } else {
                    notice(message, isError: true)
                }
            }
            guard !isClosed, connection === conn else { return }
            if case .running = phase { phase = .ready }
            noticeSignInRefusal()
        }
    }

    /// A prompt's ACP content: its text, then its files and images.
    static func promptBlocks(_ text: String, _ attachments: [ChatAttachment], notice: String? = nil) -> [JSONValue] {
        var blocks: [JSONValue] = []
        if let notice { blocks.append(["type": "text", "text": .string(notice)]) }
        if !text.isEmpty { blocks.append(["type": "text", "text": .string(text)]) }
        for a in attachments {
            switch a.kind {
            case .file(let url):
                // Mounted host paths appear at the same path in the sandbox.
                blocks.append(["type": "resource_link", "uri": .string(url.absoluteString),
                               "name": .string(url.lastPathComponent)])
            case .image(let data, let mime, _):
                blocks.append(["type": "image", "mimeType": .string(mime),
                               "data": .string(data.base64EncodedString())])
            }
        }
        return blocks
    }

    /// The agent takes a message into the turn it's running (Claude's
    /// adapter: `_session/steering`), as Claude Code does — until it says it
    /// can't, when messages queue behind the turn instead.
    private(set) var canSteer = true

    /// Hand `text` to the running turn: it shows in the transcript now and
    /// Claude reads it at once (between tool calls, or cutting its current
    /// reply short). If the turn ended meanwhile it goes as a new prompt;
    /// if the agent can't take it, it waits in the queue as before.
    private func steer(text: String, attachments: [ChatAttachment]) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { return }
        guard case .running = phase, let conn = connection, let sid = sessionID, !agentIsBehind else {
            return sendWhenReady(text: text, attachments: attachments)
        }
        let id = UUID()
        keepPictures(of: attachments, for: id)
        items.append(.user(id: id, text: trimmed, attachments: attachments.map(\.displayName)))
        if !trimmed.isEmpty { onPrompt?(trimmed) }
        let params: JSONValue = ["sessionId": .string(sid), "prompt": .array(Self.promptBlocks(trimmed, attachments)),
                                 "_meta": ["steering": ["idleBehavior": "promptRequired"]]]
        Task {
            @MainActor func takeBack() { items.removeAll { $0.id == ChatItem.user(id: id, text: "", attachments: []).id } }
            do {
                let result = try await conn.request("_session/steering", params)
                guard !isClosed, connection === conn else { return }
                if result["outcome"]?.string == "promptRequired" {
                    // The turn ended just before: a prompt of its own (shown again by `send`).
                    takeBack()
                    sendWhenReady(text: text, attachments: attachments)
                }
            } catch {
                guard !isClosed, connection === conn else { return }
                Log.info(.sbx, "chat: the agent didn't take a message mid-turn (\(error.localizedDescription)); queuing")
                canSteer = false
                takeBack()
                sendWhenReady(text: text, attachments: attachments)
            }
        }
    }

    /// Send `text` as soon as the session is ready (Shortcuts / Services
    /// "send now"); sends immediately if it already is.
    func sendWhenReady(text: String, attachments: [ChatAttachment]) {
        if phase == .ready { send(text: text, attachments: attachments); return }
        queue.append(text: text, attachments: attachments)
    }

    /// Messages waiting for the turn (or the start) to finish, shown above
    /// the composer; they go together, in order, when it does.
    @Published private(set) var queue = PromptQueue()

    /// A message is waiting for the turn (or the start) to finish.
    var hasQueued: Bool { !queue.isEmpty }

    /// Hand over the messages waiting to be sent, as one (a reconnect carries them over).
    func takeQueued() -> (text: String, attachments: [ChatAttachment])? { queue.takeAll() }

    /// Take one waiting message back out: Remove drops it, Edit puts it in the composer.
    @discardableResult
    func unqueue(_ id: QueuedPrompt.ID) -> QueuedPrompt? { queue.remove(id) }

    /// From the composer: send now, or queue it behind the running turn (or a
    /// start); false when the chat can't take it (closed), so the draft stays.
    func submit(text: String, attachments: [ChatAttachment]) -> Bool {
        // `!ls` runs in the sandbox, `&git push` on the Mac: yours, not the agent's.
        if attachments.isEmpty, let command = Self.localCommand(text) { return run(command) }
        switch phase {
        case .ready:
            // A message still waiting to go (its drain is a tick behind) goes
            // first, with this one after it in the same prompt.
            if !queue.isEmpty {
                queue.append(text: text, attachments: attachments)
                if let (all, files) = queue.takeAll() { send(text: all, attachments: files) }
            } else {
                send(text: text, attachments: attachments)
            }
            return true
        case .running where agent == .claude && canSteer:
            // Waiting messages (sent while it started) go along with this one.
            queue.append(text: text, attachments: attachments)
            if let (all, files) = queue.takeAll() { steer(text: all, attachments: files) }
            return true
        case .running, .starting: sendWhenReady(text: text, attachments: attachments); return true
        case .closed: return false
        }
    }

    /// The user stopped the current turn. The adapter answers the prompt as
    /// cancelled before it has flushed the text it already had buffered; those
    /// late chunks are dropped (until the next prompt) instead of streaming in
    /// under "You stopped this turn".
    private var stopped = false

    func cancel() {
        guard case .running = phase, let sid = sessionID else { return }
        stopped = true
        connection?.notify("session/cancel", ["sessionId": .string(sid)])
        // Every question the stopped turn was waiting on is answered "cancelled".
        for p in waitingPermissions { connection?.respond(id: p.id, result: ["outcome": ["outcome": "cancelled"]]) }
        waitingPermissions = []
        if let p = permission { answerPermission(p, optionID: nil) }
        for q in waitingQuestions { connection?.respond(id: q.rpcID, result: AgentQuestion.Answer.cancel.result) }
        waitingQuestions = []
        if let q = question { answerQuestion(q, .cancel) }
    }

    /// Answer the agent's question (and keep the exchange in the transcript).
    /// `opensLink`: a sign-in link opens on this Mac (a device has opened it itself).
    func answerQuestion(_ q: AgentQuestion, _ answer: AgentQuestion.Answer, opensLink: Bool = true) {
        if opensLink, case .url(let url, _) = q.mode, case .accept = answer { NSWorkspace.shared.open(url) }
        connection?.respond(id: q.rpcID, result: answer.result)
        notice(q.summary(of: answer), isError: false)
        waitingQuestions.removeAll { $0 == q }
        if question == q { question = waitingQuestions.isEmpty ? nil : waitingQuestions.removeFirst() }
    }

    #if DEBUG
    /// Tests: the agent asks `q` (nil: it takes its question back).
    func debugAsk(_ q: AgentQuestion?) { question = q }
    /// Tests: the agent sends this `session/update`.
    func debugApply(_ update: JSONValue) { apply(update) }
    /// Tests: a turn starts (`.running`) or ends (`.ready`) without the agent.
    func debugSetPhase(_ phase: Phase) { self.phase = phase }
    func debugSetModes(_ modes: [Choice], current: String) { self.modes = modes; currentMode = current }
    func debugNoticeSignInRefusal() { noticeSignInRefusal() }
    /// Tests: a message waits for the turn; the agent stops on its own.
    func debugQueue(_ text: String, attachments: [ChatAttachment]) { queue.append(text: text, attachments: attachments) }
    func debugFailStart(_ why: String) {
        step("It didn’t start", detail: why, error: true)
        phase = .closed("Agent failed to start: \(why)")
    }
    func debugAgentStopped() {
        canReconnect = true
        phase = .closed("Agent exited (1)")
    }
    /// A message of yours as sending makes it (its pictures kept), without an agent.
    func debugAddMessage(_ text: String, attachments: [ChatAttachment]) {
        let id = UUID()
        keepPictures(of: attachments, for: id)
        items.append(.user(id: id, text: text, attachments: attachments.map(\.displayName)))
    }
    /// Tests: Claude Code suggests a next message (as `_claude/sdkMessage` brings it).
    func debugSuggest(_ text: String?) { suggestedPrompt = text }
    /// Tests: talk to `connection` as session `sessionID` (nil and nil: as a
    /// reload or close leaves it, with the old agent going away).
    func debugAttach(_ connection: ACPConnection?, sessionID: String?) {
        self.connection = connection
        self.sessionID = sessionID
    }
    #endif

    /// Answer the pending permission prompt; nil = cancelled.
    func answerPermission(_ p: PendingPermission, optionID: String?) {
        let outcome: JSONValue = optionID.map { ["outcome": "selected", "optionId": .string($0)] }
            ?? ["outcome": "cancelled"]
        connection?.respond(id: p.id, result: ["outcome": outcome])
        waitingPermissions.removeAll { $0 == p }
        if permission == p { permission = waitingPermissions.isEmpty ? nil : waitingPermissions.removeFirst() }
    }

    func setModel(_ id: String) {
        Task { _ = await switchModel(id) }
    }

    /// Switch the session's model; false if the agent refused (with a notice),
    /// or if the chat was closed or reloaded meanwhile (silently).
    @discardableResult
    private func switchModel(_ id: String) async -> Bool {
        guard let conn = connection, let sid = sessionID, id != currentModel else { return true }
        let previous = currentModel
        currentModel = id
        do {
            if modelViaSetModel {
                _ = try await conn.request("session/set_model", ["sessionId": .string(sid), "modelId": .string(id)])
                return !isClosed && connection === conn
            }
            let result = try await conn.request("session/set_config_option", [
                "sessionId": .string(sid), "configId": "model", "value": .string(id)])
            // Closed or reloaded meanwhile: that session's options aren't this one's.
            guard !isClosed, connection === conn else { return false }
            applyConfig(result["configOptions"])
            return true
        } catch {
            // Closed or reloaded meanwhile (the request failed because its agent
            // went away): the new session has its own model, and nothing to say.
            guard !isClosed, connection === conn else { return false }
            if currentModel == id { currentModel = previous }   // still on the old one
            notice("Couldn’t switch model: \(error.localizedDescription)", isError: true)
            return false
        }
    }

    // MARK: Codex models a ChatGPT sign-in can use

    /// Codex chats run the adapter's own (newer) codex, whose default model can
    /// be one a ChatGPT sign-in can't use. The model that worked is remembered,
    /// and models that refused are skipped.
    private static let codexModelKey = "codexChatModel"
    private static let codexRefusedKey = "codexChatRefusedModels"
    private var codexRetries = 0
    /// Re-sending a turn on another model: still the same turn to everyone else.
    private var retryingTurn = false
    /// One notice for a run of refusals, updated as it goes.
    private var codexNotice: (id: UUID, refused: [String])?

    /// "gpt-6.1-sol[medium]" → "gpt-6.1-sol".
    private static func modelBase(_ id: String) -> String { id.split(separator: "[").first.map(String.init) ?? id }

    /// Start a Codex chat on the model that worked before (if it's offered),
    /// or off one known to refuse this sign-in.
    private func applyRememberedCodexModel() async {
        guard agent == .codex else { return }
        let refused = Set(UserDefaults.standard.stringArray(forKey: Self.codexRefusedKey) ?? [])
        if let saved = UserDefaults.standard.string(forKey: Self.codexModelKey), models.contains(where: { $0.id == saved }) {
            await switchModel(saved)
        } else if let current = currentModel, refused.contains(Self.modelBase(current)), let next = codexCandidate(refused: refused) {
            await switchModel(next)
        }
    }

    private func codexCandidate(refused: Set<String>) -> String? {
        let level = currentModel.flatMap { m in m.firstIndex(of: "[").map { String(m[$0...]) } } ?? ""
        let candidates = models.map(\.id).filter { !refused.contains(Self.modelBase($0)) }
        return candidates.first { !level.isEmpty && $0.hasSuffix(level) } ?? candidates.first
    }

    /// The reply was Codex saying the model isn't available with a ChatGPT
    /// account: the next model it offers (same reasoning level where it can),
    /// or nil when it's another reply or nothing's left to try.
    private func codexFallbackModel(after reply: String) -> String? {
        guard agent == .codex, reply.contains("not supported when using Codex with a ChatGPT account") else { return nil }
        var refused = Set(UserDefaults.standard.stringArray(forKey: Self.codexRefusedKey) ?? [])
        if let current = currentModel { refused.insert(Self.modelBase(current)) }
        UserDefaults.standard.set(Array(refused), forKey: Self.codexRefusedKey)
        return codexCandidate(refused: refused)
    }

    /// Claude's effort level, live (`nil` = Claude's default).
    func setEffort(_ level: String?) {
        launchEffort = level
        guard let conn = connection, let sid = sessionID else { return }
        Task {
            do {
                // Default: the level Claude picked by itself ("default" for an
                // adapter that doesn't name it).
                let r = try await conn.request("session/set_config_option", [
                    "sessionId": .string(sid), "configId": "effort", "value": .string(level ?? defaultEffort ?? "default")])
                guard !isClosed, connection === conn else { return }
                applyConfig(r["configOptions"])
            } catch {
                guard !isClosed, connection === conn else { return }
                notice("Couldn’t change the effort level: \(error.localizedDescription)", isError: true)
            }
        }
    }

    // MARK: Claude's model and effort, picked

    /// A Claude model picked for this chat (`pickClaudeModel`), shown as its
    /// model until it relaunches on it; `.some(nil)` is Default.
    @Published private(set) var pendingModel: String??
    /// Applies a Claude model or effort picked for this chat, from its chooser
    /// in the window or on a Remote Control device: the window running it sets
    /// these (`SessionSurfaces.claudeModelPicked`: the folder's from now on, a
    /// new model relaunching the chat). Nil: nothing can, so nothing's offered.
    var applyClaudeModel: ((String?) -> Void)?
    var applyClaudeEffort: ((String?) -> Void)?
    /// Whose Claude this is and where it runs ("you@x · Sandbox"), as its
    /// section says (the window sets it).
    var placeText: (() -> String?)?

    /// The Claude model its chooser shows: one just picked (until the chat
    /// relaunches on it), else the one it answered with, else its launch model.
    var displayedModel: String? {
        if let pendingModel { return pendingModel }
        return liveModel ?? launchModel
    }

    /// A Claude model picked (nil: Default). False if nothing can apply it.
    @discardableResult
    func pickClaudeModel(_ id: String?) -> Bool {
        guard let applyClaudeModel else { return false }
        if ClaudePriceBook.normalize(id ?? "") != ClaudePriceBook.normalize(launchModel ?? "") {
            pendingModel = .some(id)
        }
        applyClaudeModel(id)
        return true
    }

    /// A Claude effort picked (nil: Default). False if nothing can apply it.
    @discardableResult
    func pickClaudeEffort(_ level: String?) -> Bool {
        guard let applyClaudeEffort else { return false }
        objectWillChange.send()   // launchEffort isn't published; pages follow the chooser
        applyClaudeEffort(level)
        return true
    }

    func setMode(_ id: String) {
        guard let conn = connection, let sid = sessionID else { return }
        let previous = currentMode
        currentMode = id
        Task {
            do {
                _ = try await conn.request("session/set_mode", ["sessionId": .string(sid), "modeId": .string(id)])
            } catch {
                // Closed or reloaded meanwhile: the new session has its own mode.
                guard !isClosed, connection === conn else { return }
                if currentMode == id { currentMode = previous }   // still on the old one
                notice("Couldn’t switch mode: \(error.localizedDescription)", isError: true)
            }
        }
    }

    // MARK: Turns: Undo (rewind), background tasks, MCP — Claude, via the adapter wrapper

    /// One prompt we sent: our file-report id, its text (to find its uuid in
    /// the transcript, which is what Claude Code rewinds to).
    struct Turn { let id: String; let prompt: String; var transcriptOffset: UInt64 = 0; var uuid: String? }
    private var turns: [String: Turn] = [:]

    /// A background task the agent reported (shell, subagent, monitor).
    struct BackgroundTaskState: Equatable {
        let id: String
        var name = ""
        var description = ""
        var state = "running"
        var summary = ""
        var canStop = false
        var isRunning: Bool { !["completed", "failed", "stopped", "killed", "cancelled"].contains(state) }
    }
    @Published private(set) var backgroundTasks: [String: BackgroundTaskState] = [:]

    /// An MCP server as Claude Code sees it in this session.
    struct MCPServer: Equatable, Identifiable {
        var name: String
        var status: String          // connected | failed | needs-auth | pending | disabled
        var error: String?
        var scope: String?
        var source: String?
        var detail: String?         // command or URL
        var version: String?
        var tools: [String]
        var id: String { name }
    }
    @Published private(set) var mcpServers: [MCPServer]?

    struct RewindResult { var canRewind: Bool; var error: String?; var files: [String]; var insertions: Int; var deletions: Int }

    /// The sandshell-claude kit's wrapper is running this chat's agent: Undo
    /// and MCP status work (the launch says so on stderr).
    @Published private(set) var hasExtras = false
    /// The launch script has said its first line (the exec got into the sandbox).
    private var launchSeen = false
    private var stuckLaunchRetries = 0

    /// One request to the adapter wrapper (in the sandshell-claude kit).
    private func extra(_ request: [String: JSONValue]) async throws -> JSONValue {
        guard let conn = connection, let sid = sessionID else { throw ExtraError("The chat isn’t connected.") }
        let json = try JSONEncoder().encode(JSONValue.object(request))
        let b64 = json.base64EncodedString().replacing("+", with: "-")
            .replacing("/", with: "_").replacing("=", with: "")
        let result = try await conn.request("_session/async_task/stop",
                                            ["sessionId": .string(sid), "asyncTaskId": .string("sandshell:" + b64)])
        return result["_meta"]?["sandshell"] ?? .null
    }
    struct ExtraError: LocalizedError {
        let message: String
        init(_ m: String) { message = m }
        var errorDescription: String? { message }
    }

    /// Stop a background task (the adapter's own request).
    func stopBackgroundTask(_ id: String) async -> Bool {
        guard let conn = connection, let sid = sessionID else { return false }
        let result = try? await conn.request("_session/async_task/stop",
                                             ["sessionId": .string(sid), "asyncTaskId": .string(id)])
        let stopped = result?["stopped"]?.bool ?? false
        if stopped, var task = backgroundTasks[id] { task.state = "stopped"; backgroundTasks[id] = task }
        return stopped
    }

    /// What undoing `turn` would put back (nothing changes yet).
    func previewRewind(_ turn: String) async throws -> RewindResult {
        try await rewind(turn, dryRun: true)
    }

    /// Put the files `turn` changed back as they were before it.
    func rewind(_ turn: String) async throws -> RewindResult {
        let result = try await rewind(turn, dryRun: false)
        if result.canRewind, case .fileChanges(turn, let paths, _)? = items.first(where: { $0.id == "changes-\(turn)" }) {
            upsert(.fileChanges(turn: turn, paths: paths, restored: true))
        }
        return result
    }

    private func rewind(_ turn: String, dryRun: Bool) async throws -> RewindResult {
        guard let uuid = await promptUUID(turn) else {
            throw ExtraError("Couldn’t find that message in the conversation’s transcript.")
        }
        let r = try await extra(["op": "rewind", "uuid": .string(uuid), "dryRun": .bool(dryRun)])
        return RewindResult(canRewind: r["canRewind"]?.bool ?? false, error: r["error"]?.string,
                            files: r["filesChanged"]?.array?.compactMap(\.string) ?? [],
                            insertions: r["insertions"]?.int ?? 0, deletions: r["deletions"]?.int ?? 0)
    }

    /// The transcript's uuid for the prompt of `turn` (the adapter stamps each
    /// prompt with one; Claude Code checkpoints files per prompt uuid).
    private func promptUUID(_ turn: String) async -> String? {
        guard var t = turns[turn], let url = transcriptURL else { return nil }
        if let uuid = t.uuid { return uuid }
        let taken = Set(turns.values.compactMap(\.uuid))
        let (prompt, offset) = (t.prompt, t.transcriptOffset)
        let uuid = await Task.detached(priority: .utility) { () -> String? in
            // The prompt's line comes after where the transcript ended when it
            // was sent: the first user line there that's a prompt (not a tool
            // result or meta), matching its text when it has some.
            // (Else, from the start — Claude rewrites its last line in place,
            // so the file can shift a little — the matching prompt nearest that
            // offset: a repeated "continue" mustn't pick an earlier turn's.)
            func promptLines(from start: UInt64) -> [(id: String, said: String, at: UInt64)] {
                guard let (text, _) = ClaudeTranscriptTail.readLines(url, from: start) else { return [] }
                var found: [(String, String, UInt64)] = []
                var at = start
                for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                    defer { at += UInt64(line.utf8.count + 1) }
                    guard line.contains("\"type\":\"user\""),
                          let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                          o["isMeta"] as? Bool != true, let id = o["uuid"] as? String, !taken.contains(id),
                          let message = o["message"] as? [String: Any] else { continue }
                    let content: String
                    if let s = message["content"] as? String { content = s }
                    else if let blocks = message["content"] as? [[String: Any]] {
                        if blocks.contains(where: { $0["type"] as? String == "tool_result" }) { continue }
                        content = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: "\n")
                    } else { continue }
                    found.append((id, content.trimmingCharacters(in: .whitespacesAndNewlines), at))
                }
                return found
            }
            func matches(_ said: String) -> Bool { prompt.isEmpty || said.hasPrefix(String(prompt.prefix(200))) }
            if offset > 0, let hit = promptLines(from: offset).first(where: { matches($0.said) }) { return hit.id }
            // An attachment-only prompt has no text to find it by away from its offset.
            guard !prompt.isEmpty || offset == 0 else { return nil }
            return promptLines(from: 0).filter { matches($0.said) }
                .min { $0.at.distance(to: offset).magnitude < $1.at.distance(to: offset).magnitude }?.id
        }.value
        t.uuid = uuid
        turns[turn] = t
        return uuid
    }

    /// This conversation's Claude transcript on the host.
    private var transcriptURL: URL? {
        sessionID.map { URL(filePath: home)
            .appending(path: ".claude/projects/\(TranscriptReader.claudeEncodedDir(for: workdir))/\($0).jsonl") }
    }

    /// Claude Code's /context breakdown (nil until asked, or when the
    /// sandbox's kit predates it — then `contextUsageUnavailable` says why).
    @Published private(set) var contextUsage: ContextUsage?
    @Published private(set) var contextUsageUnavailable: String?

    func refreshContextUsage(detail: String = "full") async {
        guard hasExtras else {
            contextUsageUnavailable = "Needs the sandshell-claude kit (Folder Settings ▸ Kits)."
            return
        }
        do {
            let v = try await extra(["op": "contextUsage", "detail": .string(detail)])
            if let usage = ContextUsage(v) {
                if usage != contextUsage { contextUsage = usage }
                contextUsageUnavailable = nil
            }
        } catch {
            // An older wrapper (sandbox not rebuilt since): it answers "Unknown Sandshell request".
            contextUsageUnavailable = error.localizedDescription.contains("Unknown Sandshell request")
                ? "Rebuild this sandbox to see the breakdown (its kit predates it)." : error.localizedDescription
        }
    }

    /// Compact the conversation now (Claude Code's /compact).
    func compact() {
        guard phase == .ready else { return }
        send(text: "/compact", attachments: [])
    }

    /// Who this chat's agent is signed in as (nil: not known — an agent with
    /// no way to say, or a sandbox whose kit predates asking).
    @Published private(set) var account: AgentAccount?
    /// Told a signed-in account once it's known (the window remembers it by name).
    var onAccount: ((AgentAccount) -> Void)?

    /// Ask: Claude Code itself (through Sandshell's wrapper), or Codex's
    /// sign-in file where this Mac can read it (else sbx's proxy signs it in).
    func refreshAccount() async {
        switch agent {
        case .claude:
            guard hasExtras, let v = try? await extra(["op": "accountInfo"]) else { return }
            let found = AgentAccount.claude(v)
            if found != account { account = found }
            if let found, found.email != nil { onAccount?(found) }
        case .codex:
            let file = URL(filePath: home, directoryHint: .isDirectory).appending(path: ".codex/auth.json")
            let found = (try? Data(contentsOf: file)).flatMap(AgentAccount.codex(authJSON:))
                ?? (runsOnMac ? nil : AgentAccount(how: "sbx’s credential proxy"))
            if found != account { account = found }
        default:
            return
        }
    }

    /// Ask Claude Code which MCP servers this session has, and how they're doing.
    func refreshMCP() async throws {
        mcpServers = Self.mcpServers(try await extra(["op": "mcpStatus"]))
    }

    func reconnectMCP(_ name: String) async throws {
        mcpServers = Self.mcpServers(try await extra(["op": "mcpReconnect", "name": .string(name)]))
    }

    func setMCP(_ name: String, enabled: Bool) async throws {
        mcpServers = Self.mcpServers(try await extra(["op": "mcpToggle", "name": .string(name), "enabled": .bool(enabled)]))
    }

    static func mcpServers(_ value: JSONValue) -> [MCPServer] {
        (value.array ?? []).compactMap { s in
            guard let name = s["name"]?.string else { return nil }
            let config = s["config"]
            let detail = config?["url"]?.string
                ?? config?["command"]?.string.map { ([$0] + (config?["args"]?.array?.compactMap(\.string) ?? [])).joined(separator: " ") }
            return MCPServer(name: name, status: s["status"]?.string ?? "pending", error: s["error"]?.string,
                             scope: s["scope"]?.string, source: s["source"]?.string, detail: detail,
                             version: s["serverInfo"]?["version"]?.string,
                             tools: s["tools"]?.array?.compactMap { $0["name"]?.string } ?? [])
        }
    }

    // MARK: Following other writers

    /// Another app is mid-turn in this conversation (wrote in the last two
    /// minutes and hasn't finished): sending now would fork it.
    var otherAppIsWorking: Bool {
        // The registry knows; the transcript only hints (it said "working" and
        // wrote in the last two minutes).
        if registryReadable { return otherWriter?.isBusy ?? false }
        return otherWriterWorking && (otherWriterLastWrite.map { Date.now.timeIntervalSince($0) < 120 } ?? false)
    }

    /// Who else is writing, for messages ("the Claude app").
    private(set) var otherWriterName = "another app"

    private func startFollowing() {
        guard agent == .claude, follower == nil, let url = transcriptURL else { return }
        followURL = url
        followOffset = ClaudeTranscriptTail.fileSize(url)
        followFileID = ClaudeTranscriptTail.fileID(url)
        ownTurnEnded = nil
        sawOwnTurn = false
        watchTranscript()
        // A steady poll under the file watch: it also reads the registry, and
        // covers changes a watch can miss.
        follower = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1.5))
                guard let self else { return }
                await self.followTick()
                await self.refreshOtherWriter()
            }
        }
    }

    private func stopFollowing() {
        follower?.cancel()
        follower = nil
        fileWatch?.cancel()
        fileWatch = nil
    }

    /// Tick (coalesced over 250 ms) whenever the transcript is written; follow
    /// it to a new file if it's replaced.
    private func watchTranscript() {
        fileWatch?.cancel()
        fileWatch = nil
        guard let url = followURL else { return }
        let fd = Darwin.open(url.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename], queue: .main)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let replaced = !source.data.isDisjoint(with: [.delete, .rename])
            MainActor.assumeIsolated {
                if replaced {
                    // Rewritten by rename: watch the new file once it's there.
                    Task { [weak self] in
                        try? await Task.sleep(for: .milliseconds(300))
                        guard let self, self.follower != nil else { return }
                        self.watchTranscript()
                        self.scheduleTick()
                    }
                } else {
                    self.scheduleTick()
                }
            }
        }
        source.setCancelHandler { Darwin.close(fd) }
        source.resume()
        fileWatch = source
    }

    private func scheduleTick() {
        guard !tickScheduled else { return }
        tickScheduled = true
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self else { return }
            self.tickScheduled = false
            await self.followTick()
        }
    }

    /// Sandboxed writers found gone (killed mid-turn: their entry still says busy).
    private var goneWriters: Set<String> = []
    private var lastProbe: [String: Date] = [:]
    /// How long a busy sandboxed writer may stay silent before we look inside
    /// the sandbox for it (`registryProbeAfter` for tests).
    var registryProbeAfter: TimeInterval = 120

    /// A busy writer in a sandbox that's been silent a while: is its process
    /// still there? (At most once a minute per writer.)
    private func probeIfQuiet(_ writer: ClaudeSessionRegistry.Entry?) {
        guard let w = writer, !w.isOnThisMac, w.isBusy, let last = w.lastUpdate,
              Date.now.timeIntervalSince(last) > registryProbeAfter else { return }
        let key = ClaudeSessionRegistry.key(w)
        if let t = lastProbe[key], Date.now.timeIntervalSince(t) < 60 { return }
        lastProbe[key] = .now
        Task { [weak self] in
            guard await ClaudeSessionRegistry.sandboxedProcessIsAlive(w) == false, let self else { return }
            Log.info(.sbx, "chat: \(self.otherWriterName) (pid \(w.pid) in a sandbox) is gone; not waiting on it")
            self.goneWriters.insert(key)
            await self.refreshOtherWriter()
        }
    }

    /// Who else has this conversation open, from the registry.
    private func refreshOtherWriter() async {
        guard let sid = sessionID else { return }
        let home = registryHome ?? home
        let gone = goneWriters
        let (readable, writer) = await Task.detached(priority: .utility) {
            let dir = URL(filePath: home).appending(path: ".claude/sessions").path
            let readable = FileManager.default.fileExists(atPath: dir)
            return (readable, readable ? ClaudeSessionRegistry.otherWriter(home: home, sessionID: sid, gone: gone) : nil)
        }.value
        probeIfQuiet(writer)
        registryReadable = readable
        let wasBusy = otherWriter?.isBusy ?? false
        if writer != otherWriter { otherWriter = writer }
        if let e = writer?.entrypoint { otherWriterName = ClaudeTranscriptTail.writerName(e) }
        if wasBusy, !(writer?.isBusy ?? false) { onOtherAppIdle?() }
    }

    private func followTick() async {
        guard let url = followURL else { return }
        // Our own turns are written to the same file: skip past them, with a
        // moment after each for its last lines to land.
        if phase == .running { sawOwnTurn = true; return }
        if sawOwnTurn { sawOwnTurn = false; ownTurnEnded = .now; return }
        if let ended = ownTurnEnded {
            guard Date.now.timeIntervalSince(ended) >= 2 else { return }
            ownTurnEnded = nil
            followOffset = ClaudeTranscriptTail.fileSize(url)
            return
        }
        guard phase == .ready else { return }
        // A new conversation's transcript appears with its first turn: watch it then.
        if fileWatch == nil, FileManager.default.fileExists(atPath: url.path) {
            watchTranscript()
            followFileID = ClaudeTranscriptTail.fileID(url)
        }
        // Replaced, or rewritten shorter (Claude rewrites its trailing
        // cost-state line in place): pick up from the end of what's there now.
        let size = ClaudeTranscriptTail.fileSize(url), fileID = ClaudeTranscriptTail.fileID(url)
        if size < followOffset || (fileID != nil && followFileID != nil && fileID != followFileID) {
            Log.info(.sbx, "chat: transcript replaced or shrank; resyncing at \(size)")
            followOffset = size
            followFileID = fileID
            return
        }
        let offset = followOffset
        guard let (text, newOffset) = await Task.detached(priority: .utility, operation: {
            ClaudeTranscriptTail.readLines(url, from: offset)
        }).value, phase == .ready, followOffset == offset else { return }
        followOffset = newOffset
        // Lines our own agent writes (sdk-ts) between turns — background-task
        // notices and the like — aren't another app's.
        applyExternal(ClaudeTranscriptTail.parse(text, skippingEntrypoint: "sdk-ts"))
    }

    /// Show what another app added, as if it had happened here.
    func applyExternal(_ batch: ClaudeTranscriptTail.Batch) {
        guard batch.sawConversation else { return }
        agentIsBehind = true
        otherWriterLastWrite = .now
        if let working = batch.working {
            // Without a registry to say so, the transcript's turn end is the signal.
            if otherWriterWorking, !working, !registryReadable { onOtherAppIdle?() }
            // Pages hold a message until it's done (`RemoteWire.Status.otherApp`).
            if otherWriterWorking != working { objectWillChange.send() }
            otherWriterWorking = working
        }
        if let e = batch.entrypoint { otherWriterName = ClaudeTranscriptTail.writerName(e) }
        guard !batch.events.isEmpty else { return }
        if !inExternalRun {
            inExternalRun = true
            notice("Continued in \(otherWriterName)", isError: false)
        }
        for event in batch.events {
            switch event {
            case .user(let text, let images):
                items.append(.user(id: UUID(), text: "", attachments: []))
                addToLastMessage(text: text, pictures: images.map { ChatAttachment(kind: .image(data: $0, mimeType: "image/png", name: "Image")) })
                if !text.isEmpty { lastExternalPrompt = text }
            case .stopped:
                noticeStopped("cancelled")
            case .text(let mid, let text):
                let message = "ext-" + mid
                if case .agentText(let id, let t)? = items.last, ChatItem.id(id, isOfMessage: message) {
                    items[items.count - 1] = .agentText(id: id, text: t + "\n\n" + text)
                } else {
                    items.append(.agentText(id: ChatItem.newID(forMessage: message, thought: false, in: items), text: text))
                }
            case .thought(let mid, let text):
                items.append(.thought(id: "ext-\(mid)-\(items.count)", text: text))
            case .toolUse(let call):
                upsert(.tool(call))
            case .toolResult(let id, let output, let images, let failed):
                guard var call = toolCall(id: id) else { continue }
                call.status = failed ? "failed" : "completed"
                call.output = output
                call.images = images
                upsert(.tool(call))
            }
        }
    }

    /// Restart the agent on the same conversation (`session/load` replays it,
    /// now with the other app's turns), then send.
    private func catchUp(thenSend message: (String, [ChatAttachment])) {
        guard let sid = sessionID else { return }
        Log.info(.sbx, "chat: \(sid) changed in \(otherWriterName); reloading before sending")
        agentIsBehind = false
        inExternalRun = false
        stopFollowing()
        queue.prepend(text: message.0, attachments: message.1)
        isCatchingUp = true
        // What the reload must replay: the other app's last prompt.
        catchUpExpect = lastExternalPrompt.map { String($0.prefix(40)) }
        lastExternalPrompt = nil
        catchUpRetries = 0
        reload(sid)
    }

    private var catchUpExpect: String?
    private var lastExternalPrompt: String?
    private var catchUpRetries = 0

    /// The reload didn't replay the other app's turn (Claude Code resumed
    /// from an earlier leaf): load once more before sending.
    private func catchUpMissedTurn() -> Bool {
        // (A conversation that wouldn't load at all started fresh: nothing to retry.)
        guard isCatchingUp, let expect = catchUpExpect, let sid = sessionID, sid == resumeID else { return false }
        let replayed = items.contains { if case .user(_, let t, _) = $0 { t.contains(expect) } else { false } }
        guard !replayed, catchUpRetries < 2 else { catchUpExpect = nil; return false }
        catchUpRetries += 1
        Log.info(.sbx, "chat: \(sid) reload didn't replay the other app's last turn; loading again")
        reload(sid)
        return true
    }

    private func reload(_ sid: String) {
        pumpTask?.cancel()
        let old = connection
        connection = nil
        resumeID = sid
        items = []
        sentPictures = [:]   // the replay brings them again
        replayedPictures = [:]
        phase = .starting
        let container = containerName, match = tag.pairs[1]
        newLaunchTag()   // the reap below can't reach the relaunch
        if runsOnMac {
            // Its process group goes at once, with no chance to write on the way out.
            old?.kill()
            start()
            return
        }
        Task { [weak self] in
            // KILL first, before it sees its stdin close: a Claude Code process
            // that's allowed to exit rewrites its transcript's cost-state line
            // in place — over turns another app appended after it.
            await SbxClient.reapSessionProcessesAndWait(container: container, match: match, immediate: true)
            old?.terminate()
            // Closed meanwhile (Restart, Terminal, deleted): start nothing.
            self?.start()
        }
    }

    // MARK: Incoming

    private func handle(_ event: ACPConnection.Incoming) {
        switch event {
        case .notification("session/update", let params):
            if let update = params["update"] { apply(update) }
        case .notification("_sandshell/hold", let params):
            // From the kit's supervisor: reap it by the tag it was launched
            // with (this launch's when it started it).
            isHeld = true
            if let launch = params["launch"]?.string.flatMap(UUID.init(uuidString:)) { tag.launch = launch }
            reattached = params["reattached"]?.bool == true
            heldTurn = reattached && params["running"]?.bool == true
        case .notification("_sandshell/turnEnded", let params):
            // The turn an earlier launch left running ended.
            guard heldTurn else { return }
            heldTurn = false
            if let error = params["error"]?.string {
                notice(error, isError: true)
            } else if let reason = params["stopReason"]?.string, reason != "end_turn" {
                noticeStopped(reason)
            }
            if case .running = phase { phase = .ready }
        case .notification("_claude/sdkMessage", let params):
            guard params["sessionId"]?.string == sessionID, phase == .ready,
                  let suggestion = Self.promptSuggestion(inSDKMessage: params) else { return }
            suggestedPrompt = suggestion
        case .notification(let method, _):
            if !method.hasPrefix("_") { Log.info(.sbx, "chat: unhandled notification \(method)") }
        case .request(let id, "session/request_permission", let params):
            let opts = (params["options"]?.array ?? []).compactMap { o -> PendingPermission.Option? in
                guard let oid = o["optionId"]?.string else { return nil }
                return .init(id: oid, name: o["name"]?.string ?? oid, kind: o["kind"]?.string ?? "")
            }
            let call = params["toolCall"]
            let title = call?["title"]?.string ?? toolTitle(id: call?["toolCallId"]?.string) ?? "Allow this action?"
            if let call { apply(call.merging(["sessionUpdate": "tool_call_update"])) }
            let request = PendingPermission(id: id, title: title, options: opts)
            if permission == nil { permission = request } else { waitingPermissions.append(request) }
            onNeedsInput?(title)
        case .request(let id, "elicitation/create", let params):
            guard let q = AgentQuestion.parse(id: id, params: params) else {
                connection?.respondError(id: id, code: -32602, message: "Sandshell can't show this question")
                return
            }
            if question == nil { question = q } else { waitingQuestions.append(q) }
            onNeedsInput?(q.message)
        case .notification("elicitation/complete", _):
            break   // an MCP sign-in finished in the browser: nothing waits on it here
        case .request(let id, let method, _):
            connection?.respondError(id: id, code: -32601, message: "\(method) is not supported by Sandshell")
        case .stderr(let line):
            Log.info(.sbx, "chat[acp]: \(line)")
            if line == SbxCommand.extrasMarker { hasExtras = true; return }
            if line == SbxCommand.launchMarker {
                launchSeen = true
                step("The launch script is running in the sandbox")
                return
            }
            if line.hasPrefix("sandshell: ") { launchError = String(line.dropFirst("sandshell: ".count)) }
            // What the agent (or sbx) says while it starts.
            if phase == .starting { step(line, error: line.hasPrefix("sandshell: ") || line.lowercased().contains("error")) }
        case .closed(let status):
            permission = nil; waitingPermissions = []
            question = nil; waitingQuestions = []
            // A start that didn't get there says how the process ended, whichever
            // came first: this, or the start's own failure.
            if !startedOnce { step("The agent’s process ended (\(status))", detail: launchError, error: true) }
            if case .closed = phase { return }   // already explained (e.g. not signed in)
            let wasUp = phase == .ready || phase == .running
            canReconnect = true
            if let launchError {
                phase = .closed(launchError.prefix(1).uppercased() + launchError.dropFirst())
            } else {
                phase = .closed(status == 0 ? "The agent exited." : "The agent exited (\(status)).")
            }
            if wasUp, !isClosed {
                Log.info(.sbx, "chat: agent for \(sessionID ?? "?") exited unexpectedly (\(status))")
                onUnexpectedExit?()
            }
        }
    }

    /// The kind of the update before this one (consecutive user chunks are
    /// one prompt; a user chunk after anything else starts a new one).
    private var lastUpdateKind = ""

    private func apply(_ u: JSONValue) {
        let kind = u["sessionUpdate"]?.string ?? ""
        let previousKind = lastUpdateKind
        lastUpdateKind = kind
        switch kind {
        case "agent_message_chunk":
            if !stopped { appendText(u, thought: false) }
        case "agent_thought_chunk":
            if !stopped { appendText(u, thought: true) }
        case "user_message_chunk":
            // Our own prompts are shown when sent (and echoed mid-turn); outside a
            // turn these are a `session/load` history replay.
            guard phase != .running, let content = u["content"] else { return }
            var picture: ChatAttachment?
            if content["type"]?.string == "image", let data = content["data"]?.string.flatMap({ Data(base64Encoded: $0) }), !data.isEmpty {
                picture = ChatAttachment(kind: .image(data: data, mimeType: content["mimeType"]?.string ?? "image/png", name: "Image"))
            }
            let text = content["text"]?.string
            guard text != nil || picture != nil else { return }
            // Claude Code's note of a stopped turn, kept as a message of yours.
            if let text, TranscriptReader.isStopNote(text) { return noticeStopped("cancelled") }
            let continues = if previousKind == "user_message_chunk", case .user? = items.last { true } else { false }
            if !continues { items.append(.user(id: UUID(), text: "", attachments: [])) }
            addToLastMessage(text: text ?? "", pictures: picture.map { [$0] } ?? [])
        case "session_info_update":
            // A turn's file-change report (AIR): which files it changed.
            if hasExtras, let report = u["_meta"]?["jetbrains"]?["air"]?["agentFileChangeReport"],
               report["status"]?.string == "reported", let turn = report["requestId"]?.string,
               let paths = report["paths"]?.array?.compactMap(\.string), !paths.isEmpty {
                upsert(.fileChanges(turn: turn, paths: paths, restored: false))
            }
        case "async_task_spawned", "async_task_progress", "async_task_state_update":
            guard let id = u["asyncTaskId"]?.string else { return }
            var task = backgroundTasks[id] ?? BackgroundTaskState(id: id)
            if let v = u["name"]?.string { task.name = v }
            if let v = u["description"]?.string { task.description = v }
            if let v = u["canStop"]?.bool { task.canStop = v }
            if let v = u["state"]?.string { task.state = v }
            if let v = u["summary"]?.string { task.summary = v }
            backgroundTasks[id] = task
        case "usage_update":
            if let model = u["_meta"]?["_claude/model"]?.string { liveModel = model }
            if let used = u["used"]?.int, let size = u["size"]?.int {
                usage = Usage(used: used, size: size, cost: u["cost"]?["amount"]?.double)
            }
        case "config_option_update":
            applyConfig(u["configOptions"])
        case "tool_call", "tool_call_update":
            guard let tid = u["toolCallId"]?.string else { return }
            var call = toolCall(id: tid) ?? .init(id: tid, title: "", kind: "", status: "pending", output: "", diffs: [])
            if let t = u["title"]?.string { call.title = t }
            if let k = u["kind"]?.string { call.kind = k }
            if let s = u["status"]?.string { call.status = s }
            if let raw = u["rawInput"]?.object, let summary = Self.inputSummary(raw) { call.input = summary }
            if let content = u["content"]?.array {
                call.output = content.compactMap { $0["content"]?["text"]?.string }.joined(separator: "\n")
                call.images = content.compactMap { block -> Data? in
                    let inner = block["content"] ?? block
                    guard inner["type"]?.string == "image", let b64 = inner["data"]?.string else { return nil }
                    return Data(base64Encoded: b64)
                }
                call.diffs = content.filter { $0["type"]?.string == "diff" }.map {
                    .init(path: $0["path"]?.string ?? "", oldText: $0["oldText"]?.string, newText: $0["newText"]?.string ?? "")
                }
            }
            upsert(.tool(call))
        case "plan":
            let entries = (u["entries"]?.array ?? []).map {
                ChatItem.PlanEntry(content: $0["content"]?.string ?? "", status: $0["status"]?.string ?? "")
            }
            if let idx = items.lastIndex(where: { if case .plan = $0 { return true }; return false }) {
                if case .plan(let id, _) = items[idx] { items[idx] = .plan(id: id, entries: entries) }
            } else {
                items.append(.plan(id: UUID(), entries: entries))
            }
            if phase == .running { turnPlan = entries }
        case "available_commands_update":
            commands = (u["availableCommands"]?.array ?? []).compactMap {
                guard let name = $0["name"]?.string else { return nil }
                return Command(name: name, description: $0["description"]?.string ?? "",
                               hint: $0["input"]?["hint"]?.string)
            }
        case "current_mode_update":
            currentMode = u["currentModeId"]?.string
        case let other:
            if !unknownUpdates.contains(other) {
                unknownUpdates.insert(other)
                Log.info(.sbx, "chat: unhandled session/update \(other): \(u.compactString.prefix(400))")
            }
        }
    }

    private func appendText(_ u: JSONValue, thought: Bool) {
        if u["content"]?["type"]?.string == "image", let b64 = u["content"]?["data"]?.string,
           let data = Data(base64Encoded: b64) {
            items.append(.image(id: UUID(), data: data))
            return
        }
        guard let text = u["content"]?["text"]?.string else { return }
        let mid = u["messageId"]?.string
        // Without a messageId, chunks continue the trailing id-less item; each new one gets its own id.
        func continues(_ id: String) -> Bool { mid.map { ChatItem.id(id, isOfMessage: $0) } ?? id.hasPrefix("local-") }
        if let last = items.last {
            switch (last, thought) {
            case (.agentText(let id, let t), false) where continues(id):
                items[items.count - 1] = .agentText(id: id, text: t + text); return
            case (.thought(let id, let t), true) where continues(id):
                items[items.count - 1] = .thought(id: id, text: t + text); return
            default: break
            }
        }
        let id = mid.map { ChatItem.newID(forMessage: $0, thought: thought, in: items) } ?? "local-\(UUID().uuidString)"
        items.append(thought ? .thought(id: id, text: text) : .agentText(id: id, text: text))
    }

    /// The most telling field of a tool's raw input, for display.
    private static func inputSummary(_ raw: [String: JSONValue]) -> String? {
        for key in ["command", "file_path", "path", "pattern", "url", "query", "description"] {
            if let v = raw[key]?.string, !v.isEmpty { return v }
        }
        return nil
    }

    private func toolCall(id: String) -> ChatItem.ToolCall? {
        for item in items.reversed() { if case .tool(let c) = item, c.id == id { return c } }
        return nil
    }

    private func toolTitle(id: String?) -> String? { id.flatMap { toolCall(id: $0)?.title } }

    private func upsert(_ item: ChatItem) {
        if let idx = items.firstIndex(where: { $0.id == item.id }) { items[idx] = item } else { items.append(item) }
    }

    /// A warning in the transcript, from outside (a Claude account the sandbox can't use).
    func warn(_ text: String) { notice(text, isError: true) }

    private func notice(_ text: String, isError: Bool) {
        items.append(.notice(id: UUID(), text: text, isError: isError))
    }

    /// Why a turn ended early (ACP's `stopReason`): said once, however many say so.
    private func noticeStopped(_ reason: String) {
        let text = reason == "cancelled" ? ChatItem.stoppedText : "Stopped: \(reason)"
        if case .notice(_, text, _)? = items.last { return }
        notice(text, isError: false)
    }

    private func applyModes(_ m: JSONValue?) {
        guard let m else { return }
        modes = (m["availableModes"]?.array ?? []).compactMap {
            guard let id = $0["id"]?.string else { return nil }
            return Choice(id: id, name: $0["name"]?.string ?? id)
        }
        currentMode = m["currentModeId"]?.string
    }

    /// ACP's older session `models` field (`availableModels` + `currentModelId`),
    /// still what Gemini CLI sends; a `model` config option, when present, wins.
    private func applyModels(_ m: JSONValue?) {
        guard let list = m?["availableModels"]?.array, !list.isEmpty else { return }
        models = list.compactMap {
            guard let id = $0["modelId"]?.string else { return nil }
            return Choice(id: id, name: $0["name"]?.string ?? id)
        }
        currentModel = m?["currentModelId"]?.string
        modelViaSetModel = true
    }

    /// Session config options (ACP); only the model selector is surfaced so far.
    private func applyConfig(_ options: JSONValue?) {
        if let effort = options?.array?.first(where: { $0["id"]?.string == "effort" }) {
            let value = effort["currentValue"]?.string
            agentEffort = value == "default" ? nil : value
        }
        guard let model = options?.array?.first(where: { $0["id"]?.string == "model" }) else { return }
        if let title = Self.defaultModelTitle(model) { defaultModelTitle = title }
        models = (model["options"]?.array ?? []).compactMap {
            guard let id = $0["value"]?.string else { return nil }
            return Choice(id: id, name: $0["name"]?.string ?? id)
        }
        currentModel = model["currentValue"]?.string
        modelViaSetModel = false
    }
}

extension ChatSession {
    /// The model Claude uses for "Default", from the adapter's model option:
    /// the one it recommends (a client that asked gets it in `_meta`), or the
    /// "default" row's description of what it runs. Named as the chooser
    /// names models ("Opus 5.5"); nil if the option doesn't say.
    nonisolated static func defaultModelTitle(_ option: JSONValue) -> String? {
        let options = option["options"]?.array ?? []
        let recommended = option["_meta"]?["jetbrains"]?["air"]?["recommendedValue"]?.string
        var sources: [String] = []
        if let recommended, let entry = options.first(where: { $0["value"]?.string == recommended }) {
            sources += [entry["description"]?.string, entry["name"]?.string, recommended].compactMap { $0 }
        }
        if let entry = options.first(where: { $0["value"]?.string == "default" }) {
            sources += [entry["description"]?.string].compactMap { $0 }
        }
        for source in sources {
            if let title = ClaudeModelName.versionedTitle(in: source) { return title }
        }
        return nil
    }
}

private extension JSONValue {
    func merging(_ other: [String: JSONValue]) -> JSONValue {
        guard case .object(var o) = self else { return self }
        for (k, v) in other { o[k] = v }
        return .object(o)
    }
}

// MARK: - Export

extension ChatSession {
    /// The conversation as Markdown (File ▸ Export Conversation…): prompts,
    /// replies, tool calls by title, plans, notices.
    func markdownExport(sessionName: String) -> String {
        var out = ["# \(sessionName)", ""]
        for item in items {
            switch item {
            case .user(_, let text, let attachments):
                out += ["## You", "", text]
                if !attachments.isEmpty { out += ["", attachments.map { "📎 \($0)" }.joined(separator: "  ")] }
            case .agentText(_, let text): out += ["## \(agent.displayName)", "", text]
            case .thought: continue
            case .tool(let call): out += ["> 🔧 \(call.title)\(call.status == "failed" ? " (failed)" : "")"]
            case .plan(_, let entries):
                out += ["**Plan**", ""] + entries.map { "- [\($0.status == "completed" ? "x" : " ")] \($0.content)" }
            case .notice(_, let text, let isError): out += ["_\(isError ? "⚠️ " : "")\(text)_"]
            case .image: out += ["_(image)_"]
            case .fileChanges(_, let paths, let restored):
                out += ["_\(restored ? "Restored" : "Changed") \(paths.count) file\(paths.count == 1 ? "" : "s"): \(paths.joined(separator: ", "))_"]
            }
            out.append("")
        }
        return out.joined(separator: "\n")
    }
}

// MARK: - For pages (`ChatFeed`)

extension ChatSession {
    var feedID: UUID { ownSessionID }
    var feedStatus: RemoteWire.Status { RemoteWire.Status(self) }
    var willChange: ObservableObjectPublisher { objectWillChange }
}

// MARK: - The draft

/// A chat's draft, and who last changed it: a page's own id, the window's
/// composer, or the Mac itself (a message that came back, a draft handed over).
struct ChatDraftText: Codable, Equatable, Sendable {
    static let window = "window", mac = "mac"
    let text: String
    let by: String
}

extension ChatSession {
    /// The most of a draft that's kept.
    static let draftLimit = 200_000

    /// `text` is what's typed now: on disk at once, and to the chat's other
    /// pages once the typing pauses (the Mac's own changes, now).
    func setDraft(_ text: String, by author: String) {
        guard text != draft.text else { return }
        ComposerDrafts.save(typed: text, for: ownSessionID)
        announceDraft(ChatDraftText(text: text, by: author))
    }

    /// The draft on disk changed under the pages (`ComposerDrafts.putBack`, `restore`).
    func reloadDraft() {
        announceDraft(ChatDraftText(text: ComposerDrafts.typed(for: ownSessionID), by: ChatDraftText.mac))
    }

    private func announceDraft(_ new: ChatDraftText) {
        draft = new
        draftAnnouncement?.cancel()
        draftAnnouncement = Task { [weak self] in
            if new.by != ChatDraftText.mac { try? await Task.sleep(for: .milliseconds(400)) }
            guard !Task.isCancelled, let self else { return }
            self.objectWillChange.send()
            self.draftChanged.send(new)
        }
    }

    /// What you sent, oldest first, for ↑: messages, and the `!` / `&`
    /// commands you ran.
    var sentTexts: [String] {
        items.compactMap {
            switch $0 {
            case .user(_, let text, _): text
            case .tool(let t) where t.id.hasPrefix("local-"): t.title
            default: nil
            }
        }
    }
}

// MARK: - ! and &: commands you run yourself

extension ChatSession {
    /// Where a line starting `!` or `&` runs, said while it's typed.
    func whereItRuns(_ command: LocalCommand) -> String {
        switch command {
        case .sandbox where runsOnMac: "! runs on this Mac, in \(workdir.tildeAbbreviated), as you"
        case .sandbox: "! runs in the sandbox “\(containerName)”, in \(workdir.tildeAbbreviated)"
        case .mac: macFolder.map { "& runs on this Mac, in \($0.tildeAbbreviated), as you" }
            ?? "& runs on the Mac only from its window"
        }
    }

    /// A line you typed that's a command, not a message: `!` runs it in the
    /// session's sandbox, `&` on this Mac (in the session's folder, as you).
    enum LocalCommand: Equatable, Sendable {
        case sandbox(String), mac(String)

        var command: String {
            switch self {
            case .sandbox(let c), .mac(let c): c
            }
        }
        var sigil: String {
            switch self {
            case .sandbox: "!"
            case .mac: "&"
            }
        }
        /// Where it runs, in the card's and the agent's words.
        var place: String {
            switch self {
            case .sandbox: "in the sandbox"
            case .mac: "on the Mac"
            }
        }
    }

    /// `text` as a command (`!…`, `&…`, with something after the sigil); nil: a message.
    static func localCommand(_ text: String) -> LocalCommand? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let sigil = trimmed.first, sigil == "!" || sigil == "&" else { return nil }
        let command = trimmed.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return nil }
        return sigil == "!" ? .sandbox(command) : .mac(command)
    }

    /// The most of a command's output a card keeps, and the agent gets.
    static let commandOutputLimit = 200_000
    static let commandContextLimit = 8_000

    /// What the agent is told about a command you ran.
    static func commandContext(_ command: LocalCommand, status: Int32, output: String) -> String {
        let tail = output.count > commandContextLimit ? "…" + output.suffix(commandContextLimit) : output
        return "[I ran `\(command.command)` \(command.place) (exit \(status)). Its output:]\n```\n\(tail)\n```"
    }

    /// Run `command`: a card in the transcript, its output streaming in; the
    /// agent sees it with your next message.
    @discardableResult
    func run(_ command: LocalCommand) -> Bool {
        let id = "local-" + UUID().uuidString
        var call = ChatItem.ToolCall(id: id, title: "\(command.sigil) \(command.command)", kind: "execute",
                                     status: "in_progress", output: "", diffs: [], input: command.command)
        items.append(.tool(call))
        let itemID = ChatItem.tool(call).id
        let process = Process()
        switch command {
        case .sandbox(let c) where runsOnMac:
            // No sandbox: `!` runs where the agent does, in the chat's folder.
            process.executableURL = URL(filePath: "/bin/zsh")
            process.arguments = ["-lc", c]
            process.currentDirectoryURL = URL(filePath: workdir, directoryHint: .isDirectory)
        case .sandbox(let c):
            process.executableURL = URL(filePath: PathFixer.sbxPath())
            process.arguments = ["exec", containerName, "bash", "-lc", "cd \(SbxCommand.shellQuote(workdir)) && \(c)"]
        case .mac(let c):
            guard let folder = macFolder else {
                call.status = "failed"
                call.output = "& runs commands on the Mac, so only from Sandshell's window there."
                upsert(.tool(call))
                return true
            }
            process.executableURL = URL(filePath: "/bin/zsh")
            process.arguments = ["-lc", c]
            process.currentDirectoryURL = URL(filePath: folder, directoryHint: .isDirectory)
        }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        let started = Date.now
        let logged: [String: JSONValue] = ["id": .string(id), "session": .string(ownSessionID.uuidString),
                                           "conversation": sessionID.map { .string($0) } ?? .null]
        // Output as it comes, gathered and handed to the card at most ten
        // times a second; the card keeps the first 200 KB, and past that it's
        // read and dropped (a Task per chunk, forever, from `! yes` flooded
        // the main thread).
        let output = CommandOutputBuffer(limit: Self.commandOutputLimit)
        let show = { @MainActor [weak self] in
            let text = output.take()
            guard !text.isEmpty, let self,
                  case .tool(var c)? = self.items.first(where: { $0.id == itemID }) else { return }
            c.output += text
            self.upsert(.tool(c))
        }
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            guard output.add(data) else { return }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(100))
                show()
            }
        }
        process.terminationHandler = { [weak self] p in
            let status = p.terminationStatus
            Task { @MainActor [weak self] in
                // Let the last of the output land first.
                try? await Task.sleep(for: .milliseconds(150))
                show()
                self?.runningCommands[id] = nil
                guard let self, case .tool(var c)? = self.items.first(where: { $0.id == itemID }) else { return }
                c.status = status == 0 ? "completed" : "failed"
                if status != 0 { c.output += (c.output.isEmpty || c.output.hasSuffix("\n") ? "" : "\n") + "exit \(status)" }
                self.upsert(.tool(c))
                self.commandContext.append(Self.commandContext(command, status: status, output: c.output))
                self.commandLog.record(logged.merging(["event": "exited", "status": .number(Double(status)),
                    "seconds": .number((Date.now.timeIntervalSince(started) * 10).rounded() / 10)]) { $1 })
            }
        }
        let place: [String: JSONValue] = switch command {
        case .sandbox where runsOnMac: ["where": "mac", "folder": .string(workdir)]
        case .sandbox: ["where": "sandbox", "sandbox": .string(containerName), "folder": .string(workdir)]
        case .mac: ["where": "mac", "folder": .string(macFolder ?? "")]
        }
        commandLog.record(logged.merging(place) { $1 }.merging(
            ["event": "ran", "sigil": .string(command.sigil), "command": .string(command.command)]) { $1 })
        do {
            try process.run()
            if process.isRunning { runningCommands[id] = process }
        } catch {
            call.status = "failed"
            call.output = "Couldn’t run it: \(error.localizedDescription)"
            upsert(.tool(call))
            commandLog.record(logged.merging(["event": "failed", "error": .string(error.localizedDescription)]) { $1 })
        }
        return true
    }
}

/// A `!` / `&` command's output on its way to its card: gathered off the main
/// thread, handed over in one piece per flush, and only up to `limit` bytes
/// (the rest is read and dropped, so the command never blocks on a full pipe).
final class CommandOutputBuffer: Sendable {
    private struct State { var pending = Data(); var total = 0; var flushing = false }
    private let state = Mutex(State())
    let limit: Int

    init(limit: Int) { self.limit = limit }

    /// Keep what fits; true when the caller should schedule a flush (none is).
    func add(_ data: Data) -> Bool {
        state.withLock { s in
            guard s.total < limit else { return false }
            let kept = data.prefix(limit - s.total)
            s.pending.append(kept)
            s.total += kept.count
            guard !s.flushing else { return false }
            s.flushing = true
            return true
        }
    }

    /// What's gathered since the last take.
    func take() -> String {
        let data = state.withLock { s in
            s.flushing = false
            defer { s.pending = Data() }
            return s.pending
        }
        return String(decoding: data, as: UTF8.self)
    }
}

/// A small copy of an image attachment (pasted, or an image file), to show.
enum ImageThumbnail {
    static let maxPixels = 640

    static func png(_ attachment: ChatAttachment) -> Data? {
        let source: CGImageSource?
        switch attachment.kind {
        case .image(let data, _, _): source = CGImageSourceCreateWithData(data as CFData, nil)
        case .file(let url):
            guard isImage(attachment.displayName) else { return nil }
            source = CGImageSourceCreateWithURL(url as CFURL, nil)
        }
        guard let source else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: maxPixels]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }

    /// Whether an attachment's name says it's an image.
    static func isImage(_ name: String) -> Bool {
        ["png", "jpg", "jpeg", "gif", "heic", "heif", "webp", "tiff", "tif", "bmp"]
            .contains((name as NSString).pathExtension.lowercased())
    }
}
