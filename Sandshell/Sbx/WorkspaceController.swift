import AppKit
import Combine
import Foundation

/// Owns a single workspace and the `sbx` container(s) behind its window.
///
/// Per SPIKE-1 (GA plan §2) a sandbox is one container = one image, and
/// credential injection is fixed at create time — so a window hosts **one
/// container per agent kind**, created lazily when a session of that kind is
/// first opened. claude and claude-bedrock share a base *image* but remain
/// distinct containers (different credential service + env). Phase 1 exercises
/// only the primary agent's container; the keyed map generalizes to N.
@MainActor
final class WorkspaceController: ObservableObject {
    @Committed private(set) var workspace: Workspace
    /// Last-known container status per agent kind (nil entry = not created).
    @Committed private(set) var containers: [AgentKind: Sandbox] = [:]
    @Committed private(set) var busy = false
    @Committed private(set) var lastError: String?
    /// Human-readable description of an in-flight container build/rebuild, or nil
    /// when idle. Drives the progress banner and disables "New Session".
    @Committed private(set) var activity: String?

    /// Whether any container is currently being built or rebuilt.
    var isBuilding: Bool { containerPhases.values.contains { $0.isBuilding } }
    /// The sidebar's current selection (drives the Phase 3 terminal host).
    @Committed var selection: SidebarSelection? {
        didSet {
            pickedPlace = nil
            if case let .session(id) = selection, var rt = runtimes[id] {
                rt.isUnread = false
                runtimes[id] = rt
            }
        }
    }
    /// Live per-session status + work-time (from the agent transcript).
    @Committed private(set) var runtimes: [UUID: SessionRuntime] = [:]
    /// Each Claude session's background tasks (subagents, background shells,
    /// Monitors), kept current by the window's `BackgroundTaskMonitor`.
    @Committed private(set) var backgroundTasks: [UUID: [BackgroundTask]] = [:]
    /// Each Claude session's subagents (the sidebar shows them under it).
    @Committed private(set) var subagents: [UUID: [SubagentInfo]] = [:]
    /// Each Claude session's workflows (the Workflow tool's runs), newest last.
    @Committed private(set) var workflows: [UUID: [WorkflowRun]] = [:]
    /// Design sessions whose agent is drawing now (writing to their board
    /// during the turn): their marks and seams pulse.
    @Committed private(set) var drawingSessions: Set<UUID> = []
    /// The canvases being drawn now (their rows' spinners).
    @Committed private(set) var drawingCanvases: Set<CanvasRef> = []
    /// Each chat's boards' canvases (their pages), by board, as last read.
    @Committed private(set) var canvases: [String: [CanvasSummary]] = [:]
    /// Each chat's browsers, as its rows list them (`BrowserHub` keeps them).
    @Committed private(set) var browsers: [UUID: [BrowserSummary]] = [:]
    /// A watcher per chat's board (by `Session.boards`), and when
    /// each was last written.
    private var boardWatchers: [String: FileWatcher] = [:]
    private var boardWrites: [String: Date] = [:]
    /// When each working session's transcript was last read for its title
    /// (`shouldLookForTitle`).
    private var titleLooks: [UUID: Date] = [:]
    private var subagentPollTask: Task<Void, Never>?
    /// The subagent poll's reads, kept while their files don't change.
    let subagentReads = FileReadCache()
    /// What each sandbox is (kernel, distribution, mount types), asked once.
    @Committed private(set) var sandboxSystems: [String: SandboxSystem] = [:]
    private var probingSandboxes: Set<String> = []
    /// Authoritative lifecycle phase per agent container — the single source of
    /// truth for creation, build, running, stopped, and rebuild state.
    @Committed private(set) var containerPhases: [AgentKind: ContainerPhase] = [:]
    /// What sbx printed while (re)making each agent's sandbox — the latest
    /// build's, kept until the next (a failed one's shows beside its error).
    @Committed private(set) var buildLogs: [AgentKind: BuildLog] = [:]
    /// Bumped only on **structural** project/session changes (not selection or
    /// busy/error). The sidebar reloads on this, so opening an inline editor or
    /// changing selection doesn't tear the outline down.
    @Committed private(set) var revision = 0
    /// Fires every second — the single shared clock for all work-timer displays
    /// (replaying the latest tick on subscribe). Deliberately not `@Committed`:
    /// a tick mustn't send `objectWillChange` and re-render every SwiftUI view
    /// observing the controller. SwiftUI timers use a `TimelineView` instead.
    var clockTick: AnyPublisher<Date, Never> { clockSubject.eraseToAnyPublisher() }
    private let clockSubject = CurrentValueSubject<Date, Never>(.now)

    /// Kit startup outcome per agent container, read from the sandbox's
    /// dispatcher log after the container comes up (see `KitStartup.swift`).
    /// Absent until the first read; the UI shows nothing for an absent entry.
    /// Written only by the kit-startup extension (`WorkspaceController+KitStartup.swift`).
    @Committed var kitStartup: [AgentKind: KitStartupStatus] = [:]
    var kitStartupTasks: [AgentKind: Task<Void, Never>] = [:]
    var kitLogWindows: [AgentKind: HostTerminalWindowController] = [:]
    /// Per agent container: kits it actually has (`sbx inspect`) that differ
    /// from the workspace config — e.g. one added by hand with `sbx kit add`.
    /// Absent = in sync, not checked yet, or a rebuild is already pending.
    @Committed private(set) var kitDrift: [AgentKind: KitDrift] = [:]

    let home: URL
    /// The folder's persisted state and config, shared with any other window
    /// open on it (see `WorkspaceStore`).
    private let store: WorkspaceStore
    private var state: WorkspaceState {
        get { store.state }
        set { store.setState(newValue, by: self) }
    }
    private var config: WorkspaceConfig {
        get { store.config }
        set { store.setConfig(newValue, by: self) }
    }
    /// The window's undo manager: closing, renaming… sessions can be undone.
    weak var undoManager: UndoManager?
    /// Sessions on their way out of the sandbox to another section, while what
    /// they left running there ends: their next launch waits.
    private(set) var leaving: [UUID: Task<Void, Never>] = [:]
    /// Sessions closed in this window, most recent last (Reopen Closed Session).
    var recentlyClosed: [Session] = []
    private var containerPollTask: Task<Void, Never>?
    /// The container sync running now, and whether another was asked for meanwhile.
    private var containerSyncTask: Task<Void, Never>?
    private var containerSyncQueued = false
    private var clockCancellable: AnyCancellable?
    private var sandboxAccountCancellable: AnyCancellable?
    /// Sandboxes asked who they're signed in as, while running (`learnSandboxAccount`).
    private var askedSandboxAccounts: Set<String> = []
    /// Each sandbox's account as its Claude Code says (`ClaudeAccounts.remember`
    /// keeps it): the sidebar's heading updates when one is learned.
    @Committed private(set) var sandboxAccounts: [String: String] = [:]
    private var statusFeedCancellable: AnyCancellable?
    private var statusFeedMTime: Date?

    /// This window's appearance controller. Owns the per-root `ThemePreferences`
    /// (seeded from the global default), persists them to this root's config, and
    /// publishes the resolved palette for this window's chrome/terminals.
    let theme: ThemeController

    /// The folder's window: its other windows are light or dark as it is (`NSWindow.takeLook`).
    weak var folderWindow: NSWindow?

    /// This folder's identity (icon, color, sidebar background). Drives the
    /// sidebar header/background; editable in General.
    @Committed private(set) var rootProfile: RootProfile
    /// Custom (kit-defined) agents this workspace offers (see `availableAgents`).
    @Committed private(set) var customAgents: [AgentKind] = []
    nonisolated(unsafe) private var agentProfileObserver: NSObjectProtocol?
    nonisolated(unsafe) private var rootProfileObserver: NSObjectProtocol?
    nonisolated(unsafe) private var sortingObserver: NSObjectProtocol?
    /// The window closed. Work it started may still finish, but asks nothing.
    private(set) var isClosed = false

    /// Whether the mount-config UI should be shown before creating a container
    /// (true until the user confirms mounts for this workspace).
    var needsConfiguration: Bool { !config.configured }

    /// What couldn't be read when the folder opened (config.json: it runs on
    /// defaults; state.json: on a fresh session list), for the first window
    /// on it to say; empty after that.
    func takeOpenProblems() -> [UnreadableWorkspaceFile] { store.takeOpenProblems() }

    /// Current mount policy (for the mount-config UI to edit).
    var policy: MountPolicy { workspace.policy }

    /// `home`: a test's, else this Mac's.
    init(workspace: Workspace, store: WorkspaceStore, home: URL = .homeDirectory) {
        let config = store.config
        self.home = home
        self.workspace = workspace
        self.store = store
        self.rootProfile = RootFolderStore.profile(for: workspace.rootURL.path)
        self.theme = ThemeController(prefs: config.theme ?? ThemeDefaults.prefs)
        self.theme.persist = { [weak self] prefs in
            guard let self else { return }
            self.config.theme = prefs
            self.saveConfig()
        }
        self.customAgents = config.customAgents
        // A custom agent's name/icon/color changed (any window): redraw rows.
        agentProfileObserver = NotificationCenter.default.addObserver(
            forName: AgentProfileStore.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.revision += 1 }
        }
        // The folder's look changed (in any window on it): show it here too.
        rootProfileObserver = NotificationCenter.default.addObserver(
            forName: RootFolderStore.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let profile = RootFolderStore.profile(for: self.workspace.rootURL.path)
                if profile != self.rootProfile { self.rootProfile = profile }
            }
        }
        // Settings ▸ Appearance ▸ Sort sessions by activity.
        sortingObserver = NotificationCenter.default.addObserver(
            forName: SidebarSorting.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.revision += 1 }
        }
        // Sessions from before they had places keep the order they're in now.
        placeSessions()
        startStatusFeedPolling()
        // Another window on this folder changed it: show that here.
        store.observe(self) { [weak self] parts in self?.sharedStoreChanged(parts) }
        BrowserHub.attach(self)
    }

    deinit {
        if let agentProfileObserver { NotificationCenter.default.removeObserver(agentProfileObserver) }
        if let rootProfileObserver { NotificationCenter.default.removeObserver(rootProfileObserver) }
        if let sortingObserver { NotificationCenter.default.removeObserver(sortingObserver) }
        containerPollTask?.cancel()
        subagentPollTask?.cancel()
    }

    /// Its window closed: stop polling, and ask nothing from here on (a
    /// bring-up still running declines a rebuild rather than prompt).
    func windowClosed() {
        isClosed = true
        BrowserHub.detach(self)
        containerPollTask?.cancel()
        subagentPollTask?.cancel()
        // Its 1 Hz polls too: one left running takes the folder's agent notes
        // from the next window on it.
        statusFeedCancellable = nil
        clockCancellable = nil
        // Kit start-up followers held the controller (and ran sbx exec) for up
        // to 5 minutes after its window closed.
        kitStartupTasks.values.forEach { $0.cancel() }
        kitStartupTasks = [:]
        boardWatchers.values.forEach { $0.stop() }
        boardWatchers = [:]
    }

    // MARK: Claude model/effort + status feed

    /// `claude --model` id used for this workspace's Claude sessions (nil = default).
    var claudeModel: String? { config.claudeModel }

    /// Persist the model choice. Takes effect for sessions launched afterwards
    /// (callers restart a live session to apply it there).
    func setClaudeModel(_ id: String?) {
        let normalized = (id?.isEmpty ?? true) ? nil : id
        guard normalized != config.claudeModel else { return }
        config.claudeModel = normalized
        saveConfig()
    }

    /// `claude --effort` level used for this workspace's Claude sessions (nil = default).
    var claudeEffort: String? { config.claudeEffort }

    /// Persist the effort choice; like the model, it applies at launch.
    func setClaudeEffort(_ level: String?) {
        let normalized = (level?.isEmpty ?? true) ? nil : level
        guard normalized != config.claudeEffort else { return }
        config.claudeEffort = normalized
        saveConfig()
    }

    func claudeStatus(_ id: UUID) -> ClaudeSessionStatus? { runtimes[id]?.claudeStatus }

    /// Forget a session's status (its terminal went away) and drop the feed file
    /// so a relaunch starts clean.
    func clearClaudeStatus(_ id: UUID) {
        ClaudeStatusFeed.removeStatusFile(root: workspace.rootURL, sessionID: id)
        guard var rt = runtimes[id], rt.claudeStatus != nil else { return }
        rt.claudeStatus = nil
        runtimes[id] = rt
    }

    /// Poll the feed dir once a second while any session is live. The feed
    /// script `mv`s each report into place, which bumps the dir's mtime, so a
    /// single stat tells us whether anything changed. (Polling rather than a
    /// vnode DispatchSource: cheaper to reason about under strict concurrency,
    /// and status reports arrive at most once per assistant message.)
    private func startStatusFeedPolling() {
        guard statusFeedCancellable == nil, !isClosed else { return }
        statusFeedCancellable = Timer.publish(every: 1, tolerance: 0.2, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                self?.pollStatusFeed()
                self?.pollAgentNotes()
            }
    }

    // MARK: Agents' notes (`sandshell-notify`)

    /// The sidebar session whose processes say they're `id` (a chat that
    /// started on a warm spare carries the spare's): set by the window.
    var sessionForProcess: (UUID) -> UUID? = { _ in nil }
    private var agentNotesMTime: Date?

    private func pollAgentNotes() {
        let dir = AgentNotes.directory(root: workspace.rootURL)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: dir.path),
              let mtime = attrs[.modificationDate] as? Date, mtime != agentNotesMTime else { return }
        agentNotesMTime = mtime
        for note in AgentNotes.take(from: dir) { deliver(note) }
    }

    /// Show an agent's note: a notification (even with the session in view:
    /// the agent asked to be heard), and to the Remote Control devices that
    /// can see the session.
    func deliver(_ note: AgentNote) {
        // Whichever of the folder's windows read it: the session may run in another.
        let id = note.processSession.flatMap { process in
            state.sessions.contains { $0.id == process } ? process
                : sessionForProcess(process) ?? store.others(than: self).lazy.compactMap { $0.sessionForProcess(process) }.first
        }
        let session = id.flatMap { id in state.sessions.first { $0.id == id } }
        let name = session.map { displayName(of: $0) }
        Log.info(.workspace, "agent note from \(name ?? "an unknown session"): \(note.title ?? "") \(note.message.prefix(80))")
        NotificationManager.shared.sendAgentNote(sessionID: id, agentName: session?.agent.displayName ?? "Agent",
                                                 sessionName: name, title: note.title, message: note.message)
        if let id { RemoteHub.shared.alert(session: id, title: note.title ?? name ?? "Agent", message: note.message) }
    }

    private func pollStatusFeed() {
        guard runtimes.values.contains(where: { $0.isLive }) else { return }
        let dir = ClaudeStatusFeed.statusDir(root: workspace.rootURL)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: dir.path),
              let mtime = attrs[.modificationDate] as? Date else { return }
        guard mtime != statusFeedMTime else { return }
        statusFeedMTime = mtime
        reloadClaudeStatuses(from: dir)
    }

    private func reloadClaudeStatuses(from dir: URL) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return }
        let decoder = JSONDecoder()
        for name in names where name.hasSuffix(".json") {
            guard let id = UUID(uuidString: String(name.dropLast(5))), session(id: id) != nil,
                  let data = SandboxFile.read(dir.appending(path: name)),   // the sandbox writes these
                  let status = try? decoder.decode(ClaudeSessionStatus.self, from: data) else { continue }
            var rt = runtimes[id] ?? SessionRuntime()
            if rt.claudeStatus != status {
                rt.claudeStatus = status
                runtimes[id] = rt
            }
            // Claude names its own transcript: no need to infer it from the
            // projects dir. Makes "restart with model" resume the right conversation.
            if let sid = status.sessionID, !sid.isEmpty { setTranscriptID(id, sid) }
        }
    }

    /// Bootstrap (or load) the workspace at `root` and return a controller for
    /// a window on it (sharing the folder's store with any other window on it).
    static func open(root: URL = WorkspaceBootstrap.defaultRoot) throws -> WorkspaceController {
        let store = try WorkspaceStore.shared(root: root)
        let config = store.config
        var workspace = Workspace(
            rootURL: root, containerName: slug(for: root) + (DebugProfile.isActive ? DebugProfile.sandboxSuffix : ""),
            policy: config.policy, primaryAgent: config.primaryAgent,
            kits: config.kits.filter { !KitStore.isSandshellKit($0) })
        workspace.imageChannel = config.imageChannel
        workspace.customImage = config.customImage
        workspace.cloneRepo = config.cloneRepo ?? false
        return WorkspaceController(workspace: workspace, store: store)
    }

    /// Another window on this folder saved: take its config (mounts, agents,
    /// kits, theme) and redraw the session list from its state.
    private func sharedStoreChanged(_ parts: Set<WorkspaceStore.Part>) {
        if parts.contains(.config) {
            var w = workspace
            w.policy = config.policy
            w.primaryAgent = config.primaryAgent
            w.kits = config.kits.filter { !KitStore.isSandshellKit($0) }
            w.imageChannel = config.imageChannel
            w.customImage = config.customImage
            w.cloneRepo = config.cloneRepo ?? false
            if w != workspace { workspace = w }
            if customAgents != config.customAgents { customAgents = config.customAgents }
            if let prefs = config.theme, prefs != theme.prefs { theme.prefs = prefs }
        }
        // It closed the session selected here: nothing is selected now (⌘N, ⌘W
        // and the Session menu would act on a session that's gone).
        if parts.contains(.state) { clearSelectionIfGone() }
        // It may have adopted or ignored the kit drift shown here.
        for agent in kitDrift.keys { refreshKitDrift(for: agent) }
        // The session list (and anything drawn from config) redraws.
        revision += 1
        watchBoards()
    }

    // Current durable settings (for the Settings UI).
    var primaryAgent: AgentKind { workspace.primaryAgent }
    var archiveInterval: TimeInterval { config.archiveInterval }
    var rootURL: URL { workspace.rootURL }
    /// Host paths the workspace mounts — the only dirs a restored session can use
    /// as its working directory (History is limited to conversations within them).
    var mountRoots: [String] { resolvedMounts().map { $0.path.path } }

    /// Apply an edited mount policy (from the mount-config UI / Settings),
    /// persist it, mark configured, and (re)build every existing container so
    /// they all pick up the new mounts.
    func applyConfiguration(policy: MountPolicy) {
        workspace.policy = policy
        config.policy = policy
        config.configured = true
        saveConfig()
        // Rebuild every agent that already has a container — the primary's
        // too, if it has one (nothing knew yet on a first open). No prompt —
        // the caller (first-run / Settings ▸ Apply & Rebuild) already
        // confirmed via its own UI. None is made: a session's launch does that.
        for agent in containers.keys { rebuildContainer(for: agent) }
        if containers[workspace.primaryAgent] == nil { bringUpIfMade(workspace.primaryAgent, onMismatch: .rebuild) }
    }

    /// Take mounts set from outside (`sandshell://open`) into this open
    /// workspace (and so every window on it), and offer to rebuild each of its
    /// sandboxes whose mounts no longer match: a session launch attaches as-is,
    /// so nothing else would.
    func adoptPolicy(_ policy: MountPolicy) {
        workspace.policy = policy
        config.policy = policy
        config.configured = true
        saveConfig()
        // Each sandbox it has, or is bringing up. One in flight read the old
        // mounts: compare the new ones once it's done, rather than take its result.
        let inflight = (availableAgents + containerPhases.keys).filter { Self.bringUps[containerName(for: $0)] != nil }
        for agent in Set(containers.keys).union(inflight) {
            runAction { @MainActor in try await self.bringUpContainer(for: agent, onMismatch: .prompt, recheck: true) }
        }
    }

    /// Change the workspace's primary agent (default for the quick "+ New
    /// Session" action). Persisted. Sandboxes keep their names: the one with
    /// the bare slug stays the old primary's (`WorkspaceState.slugAgent`).
    func setPrimaryAgent(_ agent: AgentKind) {
        guard agent != workspace.primaryAgent else { return }
        // Whether or not its sandbox exists yet: one being made right now
        // records nothing until it's up, and gets the bare slug all the same.
        if state.pinSlugAgent(workspace.primaryAgent) {
            writeState()
        }
        workspace.primaryAgent = agent
        config.primaryAgent = agent
        saveConfig()
    }

    // MARK: Custom agents

    /// Every agent this workspace offers: the builtins plus its registered
    /// custom (kit-defined) agents.
    var availableAgents: [AgentKind] { AgentKind.builtins + customAgents.filter { !$0.isBuiltin } }

    /// Choose which registered custom agents this workspace offers. Persisted;
    /// no rebuild — each agent gets its own container when first used.
    func setCustomAgents(_ agents: [AgentKind]) {
        var seen = Set<AgentKind>()
        let cleaned = agents.filter { !$0.isBuiltin && seen.insert($0).inserted }
        guard cleaned != customAgents else { return }
        customAgents = cleaned
        config.customAgents = cleaned
        saveConfig()
        revision += 1
    }

    // MARK: All sandboxes (Settings ▸ Sandboxes — global, not just this workspace)

    @Committed private(set) var allSandboxes: [Sandbox] = []
    /// Sandboxes with an in-flight lifecycle action (run/stop/delete/rebuild).
    @Committed private(set) var sandboxBusy: Set<String> = []
    /// Why the last Settings ▸ Sandboxes action on a sandbox failed (shown on its row).
    @Committed private(set) var sandboxErrors: [String: String] = [:]
    /// True while `sbx ls` is being scanned (so the pane shows "Loading…", not
    /// a premature "no sandboxes" empty state).
    @Committed private(set) var sandboxesLoading = false
    /// Why the last `sbx ls` for Settings ▸ Sandboxes failed (nil once one works).
    /// The list keeps what it last showed.
    @Committed private(set) var sandboxesError: String?

    func refreshSandboxes() {
        sandboxesLoading = true
        Task {
            do {
                self.allSandboxes = try await SbxClient.shared.list()
                self.sandboxesError = nil
            } catch {
                self.sandboxesError = error.localizedDescription
                Log.error(.workspace, "sbx ls failed: \(error.localizedDescription)")
            }
            self.sandboxesLoading = false
        }
    }

    private func sandboxAction(_ name: String, _ work: @escaping () async throws -> Void) {
        sandboxBusy.insert(name)
        sandboxErrors[name] = nil
        Task {
            defer { self.sandboxBusy.remove(name) }
            do { try await work() } catch {
                self.lastError = error.localizedDescription
                self.sandboxErrors[name] = error.localizedDescription
                Log.error(.workspace, "sandbox action \(name) failed: \(error.localizedDescription)")
            }
            self.refreshSandboxes()
            self.syncContainers()
        }
    }

    /// `sbx run` is detached: stay busy until `sbx ls` says it's running (or 30 s
    /// pass), so the row flips to Stop instead of waiting for a manual refresh.
    func startSandbox(_ name: String, then: (@MainActor () -> Void)? = nil) {
        sandboxAction(name) {
            try await Self.startAndWait(name)
            then?()
        }
    }

    /// Stop the sandbox and start it again (the title bar's Restart); `then`
    /// runs once it's back up — the window restarts its sessions there.
    func restartSandbox(_ name: String, then: (@MainActor () -> Void)? = nil) {
        sandboxAction(name) {
            _ = try await SbxClient.shared.stop(name)
            try await Self.startAndWait(name)
            then?()
        }
    }

    private static func startAndWait(_ name: String) async throws {
        try await SbxClient.shared.start(name)
        for _ in 0..<30 {
            let list = (try? await SbxClient.shared.list()) ?? []
            if list.contains(where: { $0.name == name && $0.isRunning }) { return }
            try? await Task.sleep(for: .seconds(1))
        }
        throw SbxError.command("“\(name)” didn’t report running within 30 seconds — check `sbx ls`.")
    }

    /// How many sessions run in `agent`'s sandbox right now.
    func liveSessionCount(inSandboxOf agent: AgentKind) -> Int {
        sessions.filter { $0.containerAgentKind == agent && !runsOnMac($0) && runtimes[$0.id]?.isLive == true }.count
    }
    func stopSandbox(_ name: String) { sandboxAction(name) { _ = try await SbxClient.shared.stop(name) } }
    func deleteSandbox(_ name: String) { sandboxAction(name) { _ = try await SbxClient.shared.remove(name) } }

    /// Rebuild a listed sandbox. If it's one of *this* workspace's containers,
    /// go through the workspace path so it keeps the resolved mounts and kits;
    /// otherwise fall back to a generic recreate from what `sbx ls` reports.
    func rebuildSandbox(_ sandbox: Sandbox) {
        if let agent = agentForContainer(named: sandbox.name) {
            sandboxBusy.insert(sandbox.name)   // its row's buttons wait for it
            runAction { @MainActor in
                defer { self.sandboxBusy.remove(sandbox.name) }
                try await self.bringUpContainer(for: agent, onMismatch: .rebuild, force: true)
                self.refreshSandboxes()
                self.syncContainers()
            }
        } else {
            sandboxAction(sandbox.name) { _ = try await SbxClient.shared.rebuildSandbox(sandbox) }
        }
    }

    /// The workspace agent whose container has this name, if any. Searches
    /// every agent the workspace offers (builtins + registered custom agents),
    /// plus any identity it has sessions or containers for — a session may
    /// outlive its agent's registration.
    func agentForContainer(named name: String) -> AgentKind? {
        (availableAgents + state.sessions.flatMap { [$0.agent, $0.containerAgentKind] } + containers.keys)
            .first { containerName(for: $0) == name }
    }

    /// Display-only `sbx create …` for a sandbox (Sandboxes inspector / debug).
    func createCommandDisplay(for sandbox: Sandbox) -> String {
        var parts = ["sbx", "create", "--no-progress", "--name", sandbox.name]
        if let agent = agentForContainer(named: sandbox.name), let t = workspace.templateImage(for: agent) {
            parts += ["-t", t]
        }
        parts.append(sandbox.agent)
        parts += sandbox.workspaces
        return parts.joined(separator: " ")
    }

    /// Display-only post-launch `sbx exec …` one-liner for a sandbox.
    func launchCommandDisplay(for sandbox: Sandbox) -> String {
        let agent = AgentKind(rawValue: sandbox.agent)
        return SbxCommand.launchCommand(
            containerName: sandbox.name,
            workdir: sandbox.primaryWorkdir ?? "",
            agent: agent,
            sbxPath: PathFixer.sbxPath(),
            home: home.path)
    }

    /// Re-sync the workspace's own container map after a global sandbox action
    /// may have changed one of them. One pass at a time: asked again while one
    /// runs, it runs once more after it, so an older `sbx ls` never lands last
    /// (and slow ones don't pile up behind the poll).
    private func syncContainers() {
        guard containerSyncTask == nil else { containerSyncQueued = true; return }
        containerSyncTask = Task {
            repeat {
                containerSyncQueued = false
                await syncContainersPass()
            } while containerSyncQueued
            containerSyncTask = nil
        }
    }

    /// One `sbx ls` for every agent's container.
    private func syncContainersPass() async {
        // Also a sandbox shown building: with no bring-up of it left in
        // any window, nothing else would say it's done.
        let building = containerPhases.filter { $0.value.isBuilding }.map(\.key)
        // A bring-up sets the container itself: an answer from before it (or
        // from while it rebuilt) would put back what it replaced.
        let targets = Set(containers.keys).union(building).compactMap { agent -> (AgentKind, String, Int?)? in
            let name = containerName(for: agent)
            return Self.bringUps[name] == nil ? (agent, name, Self.bringUps.startedCount(name)) : nil
        }
        guard !targets.isEmpty else { return }
        // sbx didn't answer this time: that isn't "gone".
        // Another window's answer from the last few seconds will do.
        guard let list = try? await SbxClient.shared.list(within: Self.containerPollEvery - 1) else { return }
        for (agent, name, started) in targets {
            // No bring-up ran meanwhile, so a building phase is left over.
            guard Self.bringUps[name] == nil, Self.bringUps.startedCount(name) == started else { continue }
            let sb = list.first { $0.name == name }
            // Set only what changed: each set tells every observer (a chat's
            // inspector ran git and sbx policy again on every 5 s pass).
            if containers[agent] != sb { containers[agent] = sb }
            let phase: ContainerPhase = sb.map { $0.isRunning ? .running : .stopped } ?? .absent
            if containerPhases[agent] != phase { containerPhases[agent] = phase }
            // A container that (re)started outside our create path (e.g.
            // Settings ▸ Run) re-runs its startup dispatcher — follow it.
            if sb?.isRunning == true { refreshKitStartupIfNeeded(for: agent) }
            else if sb == nil { resetKitStartup(for: agent); kitDrift[agent] = nil }
        }
    }

    /// Set the auto-archive interval (seconds). Persisted; used in Phase 7.
    func setArchiveInterval(_ interval: TimeInterval) {
        guard interval != config.archiveInterval else { return }
        config.archiveInterval = interval
        saveConfig()
    }

    // MARK: - Naming & mounts

    /// `sbx`-safe container name derived from the workspace root folder
    /// (letters, numbers, `-`, `.`, `+` only; others → `-`).
    static func slug(for root: URL) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-.+")
        let lowered = root.lastPathComponent.lowercased()
        let mapped = lowered.map { allowed.contains($0) ? $0 : "-" }
        let slug = String(mapped)
        return slug.isEmpty ? "sandshell" : slug
    }

    /// Container name for an agent: the bare workspace slug for the primary
    /// agent (or the one that was primary when its sandbox was made, see
    /// `WorkspaceState.slugAgent`), `<slug>-<agent>` for the rest.
    func containerName(for agent: AgentKind) -> String {
        Self.containerName(for: agent, slug: workspace.containerName,
                           slugAgent: state.slugAgent ?? workspace.primaryAgent)
    }

    /// The sandbox name of `agent` when `slugAgent`'s has the bare `slug`.
    static func containerName(for agent: AgentKind, slug: String, slugAgent: AgentKind) -> String {
        agent == slugAgent ? slug : "\(slug)-\(agent.rawValue)"
    }

    /// The full ordered mount set for the workspace under the current policy,
    /// capped at the sbx mount limit. Logs any folders dropped by the cap.
    func resolvedMounts() -> [MountSpec] {
        let (mounts, dropped) = workspace.policy.resolved(home: home, root: workspace.rootURL,
                                                          claudeHome: claudeHome(of: .sandbox))
        if !dropped.isEmpty {
            let names = dropped.map { $0.path.lastPathComponent }.joined(separator: ", ")
            Log.info(.workspace, "mount limit (\(MountPolicy.mountLimit)) reached — dropped \(dropped.count): \(names)")
        }
        return mounts
    }

    /// A deterministic signature of a mount set; a change drives a rebuild.
    func mountSignature(_ mounts: [MountSpec]) -> String {
        mounts.map(\.spec).joined(separator: "\n")
    }

    /// The kit references applied to this workspace's sandboxes (dropping blanks).
    func resolvedKits() -> [String] {
        workspace.kits.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !KitStore.isSandshellKit($0) } + sandshellKits
    }

    /// Sandshell's own kits that are on for this workspace.
    /// Sandshell's own kits: always on (chats need them); `KitStore.kits(_:for:)`
    /// gives each sandbox its own agent's.
    var sandshellKits: [String] { KitStore.sandshellKits.map(\.ref) }

    /// Store a full kit list: Sandshell's own apart from the rest (see
    /// `WorkspaceConfig.sandshellKits`).
    private func storeKits(_ kits: [String]) {
        workspace.kits = kits.filter { !KitStore.isSandshellKit($0) }
        config.kits = workspace.kits
        config.sandshellKits = kits.filter(KitStore.isSandshellKit)
        saveConfig()
    }

    /// Look up (with `sbx kit inspect`) which agent each kit is made for and
    /// its format, where not known yet, so a sandbox only gets the kits it can
    /// take — and older-format ones are named before sbx refuses them.
    func learnKitRequirements(_ refs: [String]) async {
        for ref in refs where KitStore.needsInspection(ref) {
            if let info = await SbxClient.shared.kitInspect(ref) { KitStore.learn(ref, from: info) }
        }
    }

    private static var loggedSkips: Set<String> = []

    /// The workspace's kits in sbx's older format that `agent`'s sandbox would
    /// otherwise take: sbx refuses them beside v3 kits (`LegacyKitsError`).
    func legacyKits(for agent: AgentKind) -> [String] {
        KitStore.legacyKits(resolvedKits(), for: agent)
    }

    /// Turn kits off for this workspace (a launch failure's "Turn Off"). They
    /// were never in a sandbox (sbx refused them), so nothing is rebuilt; the
    /// next launch makes the sandbox without them.
    func turnOffKits(_ refs: [String]) {
        Log.info(.workspace, "turning off kit(s) sbx can't use here: \(refs.joined(separator: ", "))")
        storeKits(resolvedKits().filter { !refs.contains($0) })
    }

    /// Docker's own kits still on a v1/v2 reference, where Docker publishes a
    /// v3 version (`KitStore.v3Candidate`, confirmed with `sbx kit inspect`):
    /// switched to it for this workspace and in the registry, so the sandbox
    /// gets the kit instead of refusing it.
    private static var noV3Version: Set<String> = []
    private func upgradeLegacyKits(for agent: AgentKind) async {
        var swaps: [String: String] = [:]
        for ref in legacyKits(for: agent) where !Self.noV3Version.contains(ref) {
            guard let candidate = KitStore.v3Candidate(ref),
                  let info = await SbxClient.shared.kitInspect(candidate), info.schemaVersion == "3" else {
                Self.noV3Version.insert(ref)
                continue
            }
            KitStore.learn(candidate, from: info)
            swaps[ref] = candidate
        }
        guard !swaps.isEmpty else { return }
        for (old, new) in swaps {
            Log.info(.workspace, "kit \(old) is in sbx's older format: using its v3 version \(new)")
            KitStore.replace(old, with: new)
        }
        var kits: [String] = []
        for ref in resolvedKits().map({ swaps[$0] ?? $0 }) where !kits.contains(ref) { kits.append(ref) }
        storeKits(kits)
    }

    /// Before handing sbx `agent`'s kits: the older-format ones, as the error
    /// the launch failure shows (with its Turn Off).
    private func checkKitFormats(for agent: AgentKind) -> LegacyKitsError? {
        let legacy = legacyKits(for: agent)
        guard !legacy.isEmpty else { return nil }
        Log.error(.workspace, "\(agent.rawValue) sandbox: kit(s) in sbx's older format: \(legacy.joined(separator: ", "))")
        return LegacyKitsError(refs: legacy)
    }

    /// The workspace's kits a sandbox for `agent` takes, logging any left out.
    func kits(for agent: AgentKind, from refs: [String]) -> [String] {
        let kept = KitStore.kits(refs, for: agent)
        let skipped = refs.filter { !kept.contains($0) }
        let note = "\(agent.rawValue) sandbox: skipping kit(s) made for another agent, for sbx's older kit format, or already in another of its kits: "
            + skipped.joined(separator: ", ")
        // Asked every few seconds (the create signature): said once.
        if !skipped.isEmpty, Self.loggedSkips.insert(note).inserted { Log.info(.workspace, note) }
        return kept
    }

    /// Combined create-time signature (mounts + kits + base image). A change in
    /// any drives a container rebuild, since all are fixed at `sbx create`.
    /// A custom agent ignores the base-image channel (its kit names the image),
    /// so a channel change doesn't rebuild it.
    func configSignature(mounts: [MountSpec], kits: [String], agent: AgentKind) -> String {
        // Sandshell's own kits count with their generation: a chat needs the
        // adapter the current kit builds in, so a sandbox made with an older
        // one is rebuilt (sbx 0.51's v3 kits replaced the npm-at-first-start ones).
        let own = KitStore.kits(kits, for: agent).filter(KitStore.isSandshellKit)
        return mountSignature(mounts) + "\n--kits--\n"
            + KitStore.kits(kits, for: agent).filter { !KitStore.isSandshellKit($0) }.joined(separator: "\n")
            + own.map { "\n\($0)@\(KitStore.sandshellKitStamp)" }.joined()
            + "\n--image--\n" + (agent.isBuiltin ? imageSignature : "")
            + (workspace.cloneRepo ? "\n--clone--" : "")
    }

    /// Agents on a private clone of the repo (`sbx create --clone`) or on the
    /// folder itself. Takes effect at the next (re)build, like the image.
    func setCloneRepo(_ on: Bool) {
        guard on != workspace.cloneRepo else { return }
        workspace.cloneRepo = on
        config.cloneRepo = on ? true : nil
        saveConfig()
        Log.info(.workspace, "clone mode → \(on)")
    }

    // MARK: - Runner

    /// The Chats window (`ChatsHome`): chats each in a folder of their own.
    var isChats: Bool { ChatsHome.isChats(workspace.rootURL) }

    // MARK: Sections (an account in one place)

    /// The folder's sections, in the sidebar's order: an account's sandbox and
    /// Mac ones together. Any place a session runs has one, listed or not.
    var places: [AgentPlace] {
        if isChats {   // always this Mac
            return (config.places + state.sessions.map(place(of:))).filter(\.isMac).uniqued()
        }
        let all = (config.places + state.sessions.map(place(of:))).uniqued()
        let titles = all.map { accountTitle($0) }
        return titles.uniqued().flatMap { title in zip(all, titles).filter { $0.1 == title }.map(\.0) }
    }

    /// Where a session runs, and as whom (not recorded yet: the folder's own).
    func place(of session: Session) -> AgentPlace { session.place ?? defaultPlace }

    /// The section new sessions start in when no session is picked.
    var defaultPlace: AgentPlace {
        guard isChats, !config.defaultPlace.isMac else { return config.defaultPlace }
        return config.sections?.first(where: \.isMac) ?? .mac
    }

    /// An account picked in the sidebar that has no sessions yet; picking a
    /// session goes back to its own.
    var pickedPlace: AgentPlace?

    /// The section ⌘N and the like start in: the picked session's.
    var currentPlace: AgentPlace {
        if let pickedPlace, places.contains(pickedPlace) { return pickedPlace }
        if case .session(let id) = selection, let s = session(id: id) { return place(of: s) }
        return defaultPlace
    }

    func runsOnMac(_ session: Session) -> Bool { place(of: session).isMac }

    /// Whether the folder has a section on this Mac, or one in its sandbox.
    func uses(_ runner: AgentRunner) -> Bool { places.contains { $0.runner == runner } }

    /// The account a section's heading names.
    func accountTitle(_ place: AgentPlace) -> AccountTitle {
        ClaudeAccounts.title(of: place, sandbox: containerName(for: .claude),
                             email: place.isMac ? ClaudeAccounts.email(place.account, home: home) : nil)
    }

    /// The section for what's asked to run on this Mac, or in a sandbox (a
    /// link, Shortcuts, ⌥↩ in the Open palette).
    func place(in runner: AgentRunner) -> AgentPlace {
        guard !isChats, defaultPlace.runner != runner else { return defaultPlace }
        return places.first { $0.runner == runner } ?? AgentPlace(runner: runner)
    }

    /// The agent whose sandbox the sandbox section speaks for: the picked
    /// session's, else the primary agent's (or one its sessions use).
    var sandboxAgent: AgentKind {
        if case .session(let id) = selection, let s = session(id: id), !runsOnMac(s) { return s.containerAgentKind }
        let used = sessions(in: .sandbox).map(\.containerAgentKind)
        return used.contains(workspace.primaryAgent) ? workspace.primaryAgent : used.first ?? workspace.primaryAgent
    }

    /// Where new sessions start: the folder's sandbox, or this Mac.
    var opensIn: AgentRunner { defaultPlace.runner }

    /// Start new sessions in the sandbox or on this Mac from now on, when no
    /// session is picked. The ones there are stay where they run.
    func setOpensIn(_ runner: AgentRunner) {
        guard runner != opensIn, !isChats else { return }
        // Any session not recorded yet goes by the place the folder had.
        if state.recordPlaces(defaultPlace) { writeState() }
        let had = config.places, usedSandbox = uses(.sandbox)
        config.runner = runner == .sandbox ? nil : runner
        config.sections = (had + [config.defaultPlace]).uniqued()
        saveConfig()
        revision += 1
        if !usedSandbox { firstSandboxSection() }
        Log.info(.workspace, "new sessions start in → \(runner.rawValue)")
    }

    /// Add a section (or leave one that's there already).
    func addSection(_ place: AgentPlace) {
        guard !config.places.contains(place) else { return }
        if let account = place.account { ClaudeAccounts.make(account, home: home) }
        let usedSandbox = uses(.sandbox)
        config.sections = config.places + [place]
        saveConfig()
        revision += 1
        if !usedSandbox { firstSandboxSection() }
        Log.info(.workspace, "added section: \(place.runner.rawValue)\(place.account.map { " (\($0))" } ?? "")")
    }

    /// The folder has a sandbox section now: attach to its sandbox, if it was
    /// made already, as opening the window would have.
    private func firstSandboxSection() {
        guard !AppDelegate.isHostingTests else { return }
        openPrimaryContainer()
    }

    /// Remove a section and close its sessions (undo puts those back, and it
    /// with them). Its sandbox, its account and their conversations stay. The
    /// last one can't be removed.
    func removeSection(_ place: AgentPlace) {
        let left = places.filter { $0 != place }
        guard let first = left.first else { return }
        let wasDefault = defaultPlace == place
        closeSessions(sessions(in: place).map(\.id))
        config.sections = left
        if wasDefault { config.runner = first.runner == .sandbox ? nil : first.runner }
        saveConfig()
        revision += 1
        Log.info(.workspace, "removed section: \(place.runner.rawValue)\(place.account.map { " (\($0))" } ?? "")")
    }

    /// The sessions a section lists.
    func sessions(in place: AgentPlace) -> [Session] { sessions.filter { self.place(of: $0) == place } }

    /// Whether `agent` can run in `place`: anything in a sandbox, and on this
    /// Mac what it can run there.
    nonisolated static func canRun(_ agent: AgentKind, chat: Bool, in place: AgentPlace) -> Bool {
        !place.isMac || (chat ? MacAgent.supports(agent) : agent.isBuiltin)
    }

    /// The other sections a session could continue in: the folder's, and —
    /// with none in the other place yet — that place's plain one.
    func moveTargets(_ session: Session) -> [AgentPlace] {
        let here = place(of: session)
        var all = places
        if !isChats {
            for plain in [AgentPlace.sandbox, .mac] where !all.contains(where: { $0.runner == plain.runner }) { all.append(plain) }
        }
        return all.filter { target in
            guard target != here, Self.canRun(session.agent, chat: session.isChat, in: target) else { return false }
            // Only Claude has accounts here: another agent would move to the same thing.
            return session.agent == .claude || target.runner != here.runner
        }
    }

    /// Put a session in another section, with its conversation. The window
    /// has ended its agent here; the next launch is there.
    /// `leftover`: another tag its processes carry (a chat begun on a warm spare).
    func move(_ id: UUID, to place: AgentPlace, leftover: String? = nil) {
        guard let session = session(id: id), moveTargets(session).contains(place),
              let index = state.sessions.firstIndex(where: { $0.id == id }) else { return }
        let from = self.place(of: session)
        // Where its Claude keeps conversations changes: the next launch takes this one along.
        let kept = session.transcriptPlace ?? from
        state.sessions[index].transcriptPlace = claudeHome(of: kept) == claudeHome(of: place) ? nil : kept
        state.sessions[index].place = place
        // Both listed: the one it left may be empty now, and stays till it's removed.
        config.sections = (config.places + [from, place]).uniqued()
        saveConfig()
        Log.info(.workspace, "moved “\(displayName(of: session))” from \(from.runner.rawValue) to \(place.runner.rawValue)")
        // A turn left running in the sandbox would write to the same
        // conversation: the next launch waits for it to end.
        let agent = session.containerAgentKind
        if !from.isMac, containerPhases[agent] == .running {
            let container = containerName(for: agent)
            leaving[id] = Task { [weak self] in
                for match in ["SANDSHELL_SESSION=\(id.uuidString)", leftover].compactMap(\.self) {
                    await SbxClient.reapSessionProcessesAndWait(container: container, match: match)
                }
                self?.leaving[id] = nil
            }
        }
        saveState()
    }

    // MARK: - Claude account

    /// The Claude account this folder's sandboxes mount (nil: this Mac's `~/.claude`).
    var claudeAccount: String? { config.claudeAccount }

    /// A section's Claude account: the Mac one it's for, or the sandboxes'.
    func claudeAccount(of place: AgentPlace) -> String? { place.isMac ? place.account : config.claudeAccount }

    /// The folder standing for `$HOME` in Claude's paths in a section: this
    /// Mac's home, or its account's folder.
    func claudeHome(of place: AgentPlace) -> URL { ClaudeAccounts.claudeHome(claudeAccount(of: place), home: home) }

    /// Where a session's Claude conversation is now.
    func conversationHome(of session: Session) -> URL { claudeHome(of: session.transcriptPlace ?? place(of: session)) }

    /// What a session launches `agent` with as home (nil: its own): Claude's
    /// gets its section's account.
    func launchHome(for session: Session, agent: AgentKind? = nil) -> URL {
        let agent = agent ?? session.agent
        return agent == .codex || agent == .gemini ? home : claudeHome(of: place(of: session))
    }

    /// Use `account`'s folder for Claude in this workspace's sandboxes (nil:
    /// this Mac's). Takes effect at the next rebuild (its mounts change).
    func setClaudeAccount(_ account: String?) {
        let account = account.flatMap { ClaudeAccounts.isValid($0) ? $0 : nil }
        guard account != config.claudeAccount else { return }
        if let account { ClaudeAccounts.make(account, home: home) }
        // (Without sections listed, a folder on this Mac would read it back as that section's.)
        if config.sections == nil { config.sections = config.places }
        config.claudeAccount = account
        saveConfig()
        objectWillChange.send()
        Log.info(.workspace, "claude account → \(account ?? "this Mac's")")
    }

    /// Whether the workspace folder is a git repository (clone mode needs one).
    var isGitRepository: Bool {
        FileManager.default.fileExists(atPath: workspace.rootURL.appending(path: ".git").path)
    }

    /// Base-image part of the signature. Empty whenever sbx's default image is
    /// used — including Custom with a blank field — so picking a channel that
    /// resolves to the same image doesn't prompt a pointless rebuild.
    private var imageSignature: String {
        let channel = workspace.imageChannel
        if channel == .stable || (channel == .custom && workspace.customImage.isEmpty) { return "" }
        return "\(channel.rawValue):\(workspace.customImage)"
    }

    // MARK: - Base image channel

    var imageChannel: ImageChannel { workspace.imageChannel }
    var customImage: String { workspace.customImage }

    /// Change which template tag this workspace's sandboxes are created from.
    /// Persisted; takes effect on the next (re)build — the create-time signature
    /// changes, so opening the workspace offers a rebuild, and `rebuildAll()`
    /// does it right away.
    func setImageChannel(_ channel: ImageChannel, customImage: String) {
        let custom = customImage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard channel != workspace.imageChannel || custom != workspace.customImage else { return }
        workspace.imageChannel = channel
        workspace.customImage = custom
        config.imageChannel = channel
        config.customImage = custom
        saveConfig()
        Log.info(.workspace, "image channel → \(channel.rawValue)\(custom.isEmpty ? "" : " (\(custom))")")
    }

    /// Force-rebuild every container this workspace has (plus the primary).
    func rebuildAll() {
        var agents = Set(containers.keys)
        agents.insert(workspace.primaryAgent)
        for agent in agents { rebuildContainer(for: agent, force: true) }
    }

    /// Apply an edited kit set (from the Kits inspector) and persist it. When
    /// the only change is added kits, each container gets them in place via
    /// `sbx kit add` (falling back to a rebuild where sbx refuses); anything
    /// else — or `rebuild` — stops and recreates every container.
    func applyKits(_ kits: [String], rebuild: Bool = false) {
        var cleaned = kits.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        // Sandshell's own are always on: a list that leaves them out keeps them.
        cleaned += sandshellKits.filter { !cleaned.contains($0) }
        let previous = resolvedKits()
        let added = rebuild ? nil : KitDrift.additionsOnly(from: previous, to: cleaned)
        // `sbx kit add` appends, so keep the config in the container's order —
        // a later rebuild then composes the kits the same way.
        let final = added.map { previous + $0 } ?? cleaned
        storeKits(final)
        var agents = Set(containers.keys)
        agents.insert(workspace.primaryAgent)
        for agent in agents {
            if let added {
                runAction { @MainActor in
                    try await self.serializedBringUp(for: agent, joinInflight: false) {
                        try await self.performKitAdd(added, previousKits: previous, for: agent)
                    }
                }
            } else {
                // Force: also the path for reloading a kit whose *contents*
                // changed, where the kit ref set (and thus the create-time
                // signature) is identical and the unchanged-config shortcut
                // would otherwise just re-attach.
                rebuildContainer(for: agent, force: true)
            }
        }
    }

    /// Current kit set (for the Kits inspector to edit).
    var kits: [String] { resolvedKits() }

    // MARK: - Kit drift

    /// Compare the container's actual kit list (`sbx inspect --json`) with the
    /// workspace config and publish the difference in `kitDrift`. Only while
    /// the container is believed in sync: with a create-time change pending
    /// (declined rebuild prompt), a mismatch is expected and the rebuild settles it.
    /// Asked once any session launching has its `sbx exec` in.
    func refreshKitDrift(for agent: AgentKind) {
        guard !AppDelegate.isHostingTests else { return }
        let name = containerName(for: agent)
        let configured = KitStore.kits(resolvedKits(), for: agent)
        let expected = configSignature(mounts: resolvedMounts(), kits: configured, agent: agent)
        let root = workspace.rootURL
        Task { @MainActor in
            await SbxClient.afterLaunches()
            guard let actual = await SbxClient.shared.inspect(name)?.kits else { return }
            guard self.state.appliedMountSignatures[name] == expected,
                  KitStore.kits(self.resolvedKits(), for: agent) == configured else {
                self.kitDrift[agent] = nil
                return
            }
            // Nor are they drift, either way (they come and go with rebuilds).
            var drift = KitDrift.compute(containerName: name, actual: actual.filter { !KitStore.isSandshellKit($0) },
                                         configured: configured.filter { !KitStore.isSandshellKit($0) }, root: root)
            // The kit that defines this sandbox's agent isn't drift: it's how
            // the sandbox was made, and adopting it would hand it to every agent.
            drift.extra.removeAll { ref in AgentProfileStore.all.contains { $0.kitRef == ref && $0.agent == agent.rawValue } }
            let ignored = Set((self.state.ignoredKitDrift[name] ?? []).map { KitDrift.normalize($0, root: root) })
            drift.extra.removeAll { ignored.contains(KitDrift.normalize($0, root: root)) }
            let value: KitDrift? = drift.isEmpty ? nil : drift
            guard value != self.kitDrift[agent] else { return }
            self.kitDrift[agent] = value
            if let value {
                Log.info(.workspace, "kit drift in '\(name)': extra [\(value.extra.joined(separator: ", "))], missing [\(value.missing.joined(separator: ", "))]")
            }
        }
    }

    /// Make a container's extra kits part of the workspace config. The container
    /// already has them, so it stays as is; the next rebuild keeps them.
    func adoptKitDrift(for agent: AgentKind) {
        guard let drift = kitDrift[agent], !drift.extra.isEmpty else { return }
        let name = drift.containerName
        // Not those another window on the folder adopted already.
        let extra = drift.extra(notIn: resolvedKits(), root: workspace.rootURL)
        guard !extra.isEmpty else {
            kitDrift[agent] = nil
            return refreshKitDrift(for: agent)
        }
        let mounts = resolvedMounts()
        let wasInSync = state.appliedMountSignatures[name] == configSignature(mounts: mounts, kits: resolvedKits(), agent: agent)
        let registered = Set(KitStore.all.map(\.ref))
        for ref in extra where !registered.contains(ref) {
            KitStore.add(ref)
            Task {
                guard let info = await SbxClient.shared.kitInspect(ref) else { return }
                KitStore.update(ref, displayName: info.title, summary: info.description)
            }
        }
        let kits = resolvedKits() + extra
        storeKits(kits)
        if wasInSync { recordSignature(configSignature(mounts: mounts, kits: kits, agent: agent), for: name) }
        Log.info(.workspace, "adopted kit(s) from '\(name)' into the workspace: \(extra.joined(separator: ", "))")
        kitDrift[agent] = nil
        refreshKitDrift(for: agent)
    }

    /// Save what was added in `agent`'s sandbox as a kit in the workspace
    /// (`.sandshell/kits/<sandbox>-env`) and turn it on, so a rebuilt sandbox
    /// gets it all again. The sandbox itself has it already: if it matched the
    /// workspace config before, it still counts as matching. Returns the kit's path.
    ///
    /// The changes are kept beside the spec (`changes.json`): a sandbox built
    /// with the kit doesn't count the kit's own as added, so keeping again
    /// adds to them. Throws, before anything is turned on, when sbx can't read
    /// the kit: nothing may be removed on the strength of it.
    @discardableResult
    func captureChangesAsKit(_ added: SandboxChanges, for agent: AgentKind) async throws -> String {
        let sandbox = containerName(for: agent)
        let name = SandboxChanges.kitName(for: sandbox)
        let dir = workspace.rootURL.appending(path: ".sandshell/kits/\(name)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var path = dir.path(percentEncoded: false)
        if path.hasSuffix("/") { path.removeLast() }
        var changes = added
        let record = dir.appending(path: "changes.json")
        if let data = try? Data(contentsOf: record) {
            // Built without it (kept, then not rebuilt; or turned off since): what's there now is all of it.
            let builtWith = await SbxClient.shared.inspect(sandbox)?.kits
            if builtWith?.contains(where: { URL(filePath: $0).realPath == URL(filePath: path).realPath }) ?? true {
                changes = added.adding(to: try JSONDecoder().decode(SandboxChanges.self, from: data))
            }
        }
        try changes.kitSpec(name: name, sandbox: sandbox, agent: agent.rawValue)
            .write(to: dir.appending(path: "spec.yaml"), atomically: true, encoding: .utf8)
        guard var info = await SbxClient.shared.kitInspect(path), !info.isLegacy else {
            throw SbxError.command("sbx couldn’t read the kit made of what was added in “\(sandbox)” (\(path)), so nothing was changed.")
        }
        try JSONEncoder().encode(changes).write(to: record, options: .atomic)
        // It's this agent's, whether or not its spec could say so — and no
        // longer in the older format, as one kept by an earlier Sandshell was.
        info.requires = .init(agent: agent.rawValue)
        info.kind = "mixin"
        KitStore.learn(path, from: info)
        let mounts = resolvedMounts()
        let wasInSync = state.appliedMountSignatures[sandbox] == configSignature(mounts: mounts, kits: resolvedKits(), agent: agent)
        KitStore.add(path)
        KitStore.update(path, displayName: "What was added in \(sandbox)", summary: changes.summary)
        if !resolvedKits().contains(path) {
            let kits = resolvedKits() + [path]
            storeKits(kits)
            if wasInSync { recordSignature(configSignature(mounts: mounts, kits: kits, agent: agent), for: sandbox) }
        }
        Log.info(.workspace, "captured what was added in '\(sandbox)' as the kit \(path): \(changes.summary)")
        return path
    }

    /// Leave a container's extra kits alone and stop reporting them; the next
    /// rebuild (which uses the workspace config) drops them.
    func ignoreKitDrift(for agent: AgentKind) {
        guard let drift = kitDrift[agent] else { return }
        state.ignoredKitDrift[drift.containerName, default: []] += drift.extra
        writeState()
        kitDrift[agent] = nil
    }

    /// Edit this folder's identity (icon/color/sidebar bg) — applied to the
    /// registry's copy (another window may have changed another part of it),
    /// persisted, and republished so the sidebar re-renders live.
    func updateRootProfile(_ edit: (inout RootProfile) -> Void) {
        var profile = RootFolderStore.profile(for: workspace.rootURL.path)
        edit(&profile)
        RootFolderStore.upsert(profile)
        rootProfile = profile
    }

    // MARK: - Lifecycle

    /// Opening the window: attach to the primary agent's sandbox if it was
    /// made already (offering a rebuild if its mounts changed). One that
    /// doesn't exist yet waits for the first session that needs it — building
    /// it (an image pull, kits) is too slow to do before anyone asked.
    func openPrimaryContainer() {
        guard uses(.sandbox) else { return }
        bringUpIfMade(workspace.primaryAgent, onMismatch: .prompt)
    }

    /// Bring up `agent`'s sandbox only if it exists (or a bring-up of it is
    /// under way); otherwise just record that it's absent.
    private func bringUpIfMade(_ agent: AgentKind, onMismatch: MismatchAction) {
        runAction { @MainActor in
            let name = self.containerName(for: agent)
            if Self.bringUps[name] == nil, try await SbxClient.shared.status(name: name) == nil {
                // A session's launch may have started making it meanwhile.
                guard Self.bringUps[name] == nil else { return }
                self.containers[agent] = nil
                self.containerPhases[agent] = .absent
                Log.info(.workspace, "no sandbox '\(name)' yet: made when a session needs it")
                return
            }
            // One that asks (the window opening) waits out a bring-up under way
            // and then looks again: joining it took that one's answer, and the
            // chats a window restores attach as they are, so a sandbox behind
            // Sandshell's kit was never offered its rebuild.
            try await self.bringUpContainer(for: agent, onMismatch: onMismatch, recheck: onMismatch == .prompt)
        }
    }

    /// Keep the window's live state current: container phases, subagents and
    /// the work timers' clock. Started once per window, whether its folder is
    /// configured yet or not (each poller starts only once).
    func startMonitoring() {
        startContainerPolling()
        startSubagentPolling()
        startClock()
        // Who the Claude sandbox is signed in as, once it's running.
        if sandboxAccountCancellable == nil {
            // Asked again each time it starts (a rebuild, or a sign-in since).
            sandboxAccountCancellable = $containerPhases.map { $0[.claude] == .running }.removeDuplicates()
                .sink { [weak self] running in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if running { await self.learnSandboxAccount() } else { self.askedSandboxAccounts.removeAll() }
                    }
                }
        }
    }

    /// Ask Claude Code in the running Claude sandbox who it's signed in as
    /// (`claude auth status`): sbx's sign-in, which a chat in it can't name
    /// (behind sbx's proxy it has only a placeholder token), or the folder's
    /// own account (`CLAUDE_CONFIG_DIR`). Each time it's seen running; never
    /// starts one (`sbx exec` would).
    func learnSandboxAccount() async {
        let name = containerName(for: .claude)
        guard !isChats, containerPhases[.claude] == .running, askedSandboxAccounts.insert(name).inserted else { return }
        let ownAccount = config.claudeAccount != nil
        // The config its chats launch with (the Mac's ~/.claude, mounted, or the folder's account's).
        let configDir = claudeHome(of: .sandbox).appending(path: ".claude").path(percentEncoded: false)
        let script = "CLAUDE_CONFIG_DIR=\(SbxCommand.shellQuote(configDir)) claude auth status 2>/dev/null"
        guard let output = await SbxClient.shared.exec(inSandbox: name, script: script),
              let email = ClaudeAccounts.email(fromAuthStatus: output) else {
            Log.info(.workspace, "'\(name)': Claude Code didn't say who it's signed in as")
            return
        }
        ClaudeAccounts.remember(email, for: ClaudeAccounts.sandboxKey(name))
        // sbx's one sign-in, unless this sandbox has its own key or account.
        if !ownAccount, await !SbxClient.shared.anthropicSecretScopes(sandbox: name).own {
            ClaudeAccounts.remember(email, for: ClaudeAccounts.sharedSandboxKey)
        }
        sandboxAccounts[name] = email
    }

    /// Every few seconds: the subagents each Claude session's transcript has
    /// (its `subagents/` folder), with the states the task monitor knows.
    private func startSubagentPolling() {
        guard subagentPollTask == nil else { return }
        subagentPollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refreshSubagents()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    func refreshSubagents() async {
        var targets: [(UUID, URL, [String: BackgroundTask.State], Date?)] = []
        for session in sessions where session.agent == .claude {
            // Looked up each time (a stat): a folder rename moves conversations.
            guard let tid = session.transcriptID,
                  let url = TranscriptReader.transcriptURL(agent: .claude, workdir: session.conversationWorkdir,
                                                           home: conversationHome(of: session), id: tid) else { continue }
            let known = Dictionary((backgroundTasks[session.id] ?? []).filter { $0.kind == .agent }.map { ($0.id, $0.state) },
                                   uniquingKeysWith: { a, _ in a })
            // A foreground subagent runs while the turn that started it does (set only while working).
            targets.append((session.id, url, known, runtimes[session.id]?.workingSince))
        }
        let cache = subagentReads
        let (found, runs) = await Task.detached(priority: .utility) { () -> ([UUID: [SubagentInfo]], [UUID: [WorkflowRun]]) in
            var out: [UUID: [SubagentInfo]] = [:], runs: [UUID: [WorkflowRun]] = [:]
            for (id, url, known, since) in targets {
                let list = SubagentScanner.scan(sessionID: id, transcript: url, known: known, parentWorkingSince: since, cache: cache)
                if !list.isEmpty { out[id] = Array(list.suffix(12)) }
                let wf = WorkflowScanner.scan(transcript: url, cache: cache)
                if !wf.isEmpty { runs[id] = Array(wf.suffix(12)) }
            }
            cache.sweep()
            return (out, runs)
        }.value
        if found != subagents { subagents = found }
        if runs != workflows { workflows = runs }
    }

    /// Poll workspace container status every 5 s so `containerPhases` stays
    /// accurate without requiring explicit actions to trigger `syncContainers`.
    private func startContainerPolling() {
        guard containerPollTask == nil else { return }
        containerPollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.containerPollEvery))
                guard let self else { return }   // the window closed
                // An `sbx ls` a window every 5 s, in the background too: less often there.
                guard Self.containerPollDue(since: self.lastContainerPoll, appActive: NSApp.isActive) else { continue }
                self.pollContainers()
            }
        }
    }

    private var lastContainerPoll = Date.now

    private func pollContainers() {
        lastContainerPoll = .now
        syncContainers()
    }

    nonisolated static let containerPollEvery: TimeInterval = 5
    nonisolated static let containerPollInBackground: TimeInterval = 30

    /// Whether the container poll asks sbx again: every 5 s while the app's
    /// in front, every 30 s while it isn't (back in front, at the next tick).
    nonisolated static func containerPollDue(since last: Date, appActive: Bool, now: Date = .now) -> Bool {
        now.timeIntervalSince(last) >= (appActive ? containerPollEvery : containerPollInBackground) - 0.5
    }

    /// Start the shared 1-second clock that drives all work-timer displays.
    private func startClock() {
        guard clockCancellable == nil, !isClosed else { return }
        clockCancellable = Timer.publish(every: 1, tolerance: 0.1, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] date in
                self?.clockSubject.send(date)
                if self?.boardWrites.isEmpty == false { self?.updateDrawing(at: date) }
            }
        watchBoards()
    }

    /// What to do when an existing container's mounts no longer match the policy.
    private enum MismatchAction {
        case prompt    // ask before destroying (launch / open)
        case attach    // leave as-is (session launch shouldn't surprise-rebuild)
        case rebuild   // rebuild without asking (user already chose Apply)
    }

    /// Rebuild the agent's container to match the current policy without asking
    /// (the caller, e.g. Settings ▸ Apply & Rebuild, already confirmed).
    func rebuildContainer(for agent: AgentKind, force: Bool = false) {
        runAction { @MainActor in try await self.bringUpContainer(for: agent, onMismatch: .rebuild, force: force) }
    }

    /// Bring the agent's container up and return its name once ready (for
    /// launching a session). Attaches as-is on a mount mismatch — a session
    /// launch shouldn't trigger a surprise rebuild. Returns nil on failure.
    func ensureContainerReady(for agent: AgentKind) async -> String? {
        busy = true
        defer { busy = false }
        defer { activity = nil }
        do {
            try await bringUpContainer(for: agent, onMismatch: .attach)
            lastError = nil
            return containerName(for: agent)
        } catch {
            lastError = error.localizedDescription
            Log.error(.workspace, "ensureContainerReady(\(agent.rawValue)) failed: \(error.localizedDescription)")
            return nil
        }
    }

    /// In-flight bring-ups by container name, across every window: sbx names are
    /// global, and the windows on one folder share its sandboxes. Opening a
    /// workspace (startup `openPrimaryContainer`) and launching its selected session
    /// (`ensureContainerReady`) — or two windows on one folder — bring the same
    /// container up at once; without this each saw "no sandbox" and ran its own
    /// `sbx create`, or each rebuilt it (one removing what the other was making).
    private static let bringUps = BringUps()

    /// Bring a container up, joining one already in flight for it when that
    /// one's result will do. A forced rebuild, or a check against a config
    /// that just changed (`recheck`, and every rebuild to match the config —
    /// the in-flight one may have read the old one), waits for it, then runs its own.
    private func bringUpContainer(for agent: AgentKind, onMismatch: MismatchAction,
                                  force: Bool = false, recheck: Bool = false) async throws {
        try await serializedBringUp(for: agent, joinInflight: !force && !recheck && onMismatch != .rebuild) {
            try await self.performBringUp(for: agent, onMismatch: onMismatch, force: force)
        }
    }

    /// Run `work` as the container's only bring-up. With `joinInflight`, an
    /// in-flight one is the result; otherwise wait it out, then run `work`.
    private func serializedBringUp(for agent: AgentKind, joinInflight: Bool,
                                   _ work: @escaping @MainActor () async throws -> Void) async throws {
        let name = containerName(for: agent)
        if joinInflight, let inflight = Self.bringUps[name] { return try await join(inflight, for: agent) }
        // No suspension between these two: nothing else starts one in between.
        await Self.bringUps.waitUntilIdle(name)
        try await Self.bringUps.run(name, owner: ObjectIdentifier(self), work)
    }

    /// Wait for an in-flight bring-up. One another window started set that
    /// window's view of the container, so take this one's from sbx once no
    /// other window is bringing it up: that window's session launch often
    /// attaches right after its rebuild, and an attach says nothing here (this
    /// window would keep showing "Rebuilding…" for good).
    private func join(_ inflight: BringUps.Entry, for agent: AgentKind) async throws {
        guard inflight.owner != ObjectIdentifier(self) else { return try await inflight.task.value }
        do {
            try await inflight.task.value
        } catch {
            containerPhases[agent] = .failed(error.localizedDescription)
            throw error
        }
        let name = containerName(for: agent)
        while true {
            while let next = Self.bringUps[name] {
                // This window's own sets the container here itself.
                if next.owner == ObjectIdentifier(self) { return try await next.task.value }
                await Self.bringUps.waitOut(next, name)
            }
            let started = Self.bringUps.startedCount(name)
            let sandbox: Sandbox?
            do {
                sandbox = try await SbxClient.shared.status(name: name)
            } catch {
                // sbx didn't answer: the bring-up is over all the same, so
                // don't leave this window building (its panes wait on that).
                if containerPhases[agent]?.isBuilding == true {
                    containerPhases[agent] = .failed(error.localizedDescription)
                }
                throw error
            }
            // One started while sbx answered: take the container after it.
            guard Self.bringUps[name] == nil, Self.bringUps.startedCount(name) == started else { continue }
            containers[agent] = sandbox
            containerPhases[agent] = sandbox.map { $0.isRunning ? .running : .stopped } ?? .absent
            guard sandbox != nil else { return }
            refreshKitStartupIfNeeded(for: agent)
            refreshKitDrift(for: agent)
            return
        }
    }

    /// A bring-up is (re)making `agent`'s sandbox: say so here and in the other
    /// windows on the folder, which drop their sessions in a sandbox being
    /// rebuilt (as this one's panes do) and take the new one when it's up.
    private func beginBuilding(_ agent: AgentKind, _ phase: ContainerPhase, _ activity: String) {
        func show(in window: WorkspaceController) {
            // Phase first: the activity's observers read which sandbox it is.
            window.containerPhases[agent] = phase
            window.activity = activity
            window.resetKitStartup(for: agent)
            window.kitDrift[agent] = nil
            window.buildLogs[agent] = BuildLog()
        }
        show(in: self)
        let name = containerName(for: agent)
        for window in store.others(than: self) where !window.isClosed && window.containerName(for: agent) == name {
            show(in: window)
            window.runAction { @MainActor in try await window.bringUpContainer(for: agent, onMismatch: .attach) }
        }
    }

    /// Where a build of `agent`'s sandbox reports sbx's progress: its log here
    /// and in the other windows on the folder (they show the build too).
    private func buildProgress(for agent: AgentKind) -> SbxClient.ProgressHandler {
        let name = containerName(for: agent)
        return { [weak self] lines in
            guard let self else { return }
            for window in [self] + self.store.others(than: self)
            where !window.isClosed && window.containerName(for: agent) == name {
                window.buildLogs[agent, default: BuildLog()].append(lines)
            }
        }
    }

    /// Add kits to an existing container with `sbx kit add`, one ref at a time.
    /// Falls back to a full rebuild when the container is absent, has other
    /// create-time changes pending (mounts, image), or sbx refuses a kit.
    private func performKitAdd(_ refs: [String], previousKits: [String], for agent: AgentKind) async throws {
        let name = containerName(for: agent)
        let mounts = resolvedMounts()
        guard try await SbxClient.shared.status(name: name) != nil,
              state.appliedMountSignatures[name] == configSignature(mounts: mounts, kits: previousKits, agent: agent) else {
            return try await performBringUp(for: agent, onMismatch: .rebuild, force: true)
        }
        await learnKitRequirements(refs)
        // Beside the kits it has: one of those may bring the same already (beads, in berg's).
        let previous = kits(for: agent, from: previousKits), wanted = kits(for: agent, from: previousKits + refs)
        // One it has would now be brought twice (berg added beside beads): only a rebuild drops it.
        guard Set(previous).isSubset(of: wanted) else {
            return try await performBringUp(for: agent, onMismatch: .rebuild, force: true)
        }
        let refs = refs.filter(wanted.contains)
        guard !refs.isEmpty else {
            // None of them is for this agent's sandbox: it's already as configured.
            recordSignature(configSignature(mounts: mounts, kits: resolvedKits(), agent: agent), for: name)
            return
        }
        await offerXcodeBeforeBuilding(name)
        await offerReadyMadeKits(refs)
        Log.info(.workspace, "adding \(refs.count) kit(s) to '\(name)' with sbx kit add")
        // "Rebuilding…": the recreate swaps the container, so its sessions end
        // just as in a rebuild (the detail pane drops their terminals on this prefix).
        beginBuilding(agent, .rebuilding, "Rebuilding \(name) — adding \(refs.count == 1 ? "a kit" : "\(refs.count) kits")…")
        for ref in refs {
            let reason: String
            do {
                let out = try await SbxClient.shared.kitAdd(sandbox: name, ref: ref, cwd: workspace.rootURL.path,
                                                            onProgress: buildProgress(for: agent))
                if out.ok { continue }
                reason = out.stderr.isEmpty ? out.stdout : out.stderr
            } catch {
                reason = error.localizedDescription
            }
            // An older-format kit: marked, so the rebuild names it instead of making the sandbox.
            _ = LegacyKitsError.from(message: reason, kits: [ref])
            Log.info(.workspace, "sbx kit add \(ref) → '\(name)' not applied (\(reason)); rebuilding instead")
            return try await performBringUp(for: agent, onMismatch: .rebuild, force: true)
        }
        recordSignature(configSignature(mounts: mounts, kits: resolvedKits(), agent: agent), for: name)
        let sandbox: Sandbox
        do {
            sandbox = try await SbxClient.shared.waitUntilRunning(name: name, timeout: 60)
        } catch {
            containerPhases[agent] = .failed(error.localizedDescription)
            throw error
        }
        containers[agent] = sandbox
        containerPhases[agent] = .running
        refreshKitStartup(for: agent)
        refreshKitDrift(for: agent)
        // The swapped-in container may not carry a loaded server over.
        await loadXcode(into: name)
    }

    /// Shared create/attach/rebuild core for an agent's container. `force`
    /// rebuilds even when the mounts are unchanged.
    private func performBringUp(for agent: AgentKind, onMismatch: MismatchAction,
                                force: Bool) async throws {
        // Mirror host MCP configs and OAuth tokens into the bind-mounted claude
        // config dir before the container starts (ported from sbx-ui projects.rs).
        // When sbx's proxy holds the Claude login, sandboxes authenticate through
        // it, so the Keychain login stays out of the file (a sandbox refreshing
        // from it would rotate the host's refresh token).
        let name = containerName(for: agent)
        let homeURL = home
        // Nothing below changes what `sbx ls` says: ask while the rest runs.
        async let listing = SbxClient.shared.status(name: name)
        let proxied = await SbxClient.shared.hasAnthropicSecret(sandbox: name)
        // A Claude account of the workspace's own keeps to itself: nothing of the Mac's goes in.
        let ownAccount = config.claudeAccount != nil
        await Task.detached(priority: .utility) {
            guard !ownAccount else { return }
            ClaudeConfigSync.syncMCPServers(home: homeURL)
            ClaudeConfigSync.syncCredentialsFromKeychain(home: homeURL, includeClaudeLogin: !proxied)
        }.value

        let mounts = resolvedMounts()
        await KitStore.publishedKitsChecked.value
        await learnKitRequirements(resolvedKits())
        await upgradeLegacyKits(for: agent)
        var kits = kits(for: agent, from: resolvedKits())
        var signature = configSignature(mounts: mounts, kits: kits, agent: agent)

        let existing = try await listing
        // A new sandbox: first, the kits Sandshell offers every one (beads).
        if existing == nil, await offerKitsBeforeCreating(for: agent) {
            await learnKitRequirements(resolvedKits())
            kits = self.kits(for: agent, from: resolvedKits())
            signature = configSignature(mounts: mounts, kits: kits, agent: agent)
        }
        let built: Sandbox
        if let existing {
            // A custom agent whose kit is no longer registered can't be
            // recreated: its sandbox is kept as it is — not offered a rebuild,
            // and a requested one fails saying why.
            let cannotRecreate = SbxClient.cannotRecreate(agent, sandbox: name)
            // Decide whether to rebuild. `force` skips the unchanged-mounts
            // shortcut (a requested rebuild with the config unchanged).
            if !force {
                if state.appliedMountSignatures[name] == signature {
                    Log.info(.workspace, "attached to existing container '\(name)' (\(mounts.count) mounts)")
                    containers[agent] = existing
                    containerPhases[agent] = existing.isRunning ? .running : .stopped
                    refreshKitStartupIfNeeded(for: agent)
                    refreshKitDrift(for: agent)
                    return
                }
                // Made with a generation of Sandshell's own kit its chats can't
                // start on (before sbx 0.51's v3 kits, the adapter isn't built
                // in): rebuilt, whatever the caller would allow. A newer one
                // that's only behind (a tool or skill since added) is a mismatch
                // like any other: asked about when the window opens.
                let applied = state.appliedMountSignatures[name] ?? ""
                let ownKits = KitStore.kits(kits, for: agent).filter(KitStore.isSandshellKit)
                let staleOwnKit = KitStore.hasOwnKit(ownKits, olderThan: KitStore.sandshellKitRequiredGeneration, in: applied)
                let kitUpdateOnly = KitStore.hasOwnKitBehind(ownKits, in: applied)
                    && KitStore.atCurrentGeneration(applied, kits: ownKits) == signature
                if staleOwnKit, cannotRecreate == nil {
                    Log.info(.workspace, "'\(name)' predates Sandshell's current \(agent.rawValue) kit: rebuilding it")
                } else if kitUpdateOnly {
                    Log.info(.workspace, "'\(name)' has an older \(agent.rawValue) kit than Sandshell's (\(onMismatch))")
                }
                func keepAsIs() {
                    containers[agent] = existing
                    containerPhases[agent] = existing.isRunning ? .running : .stopped
                    refreshKitStartupIfNeeded(for: agent)
                    refreshKitDrift(for: agent)
                }
                let required = staleOwnKit && cannotRecreate == nil
                switch required ? .rebuild : onMismatch {
                case .attach:
                    return keepAsIs()
                case .prompt, .rebuild:
                    // Asked (or required): what was installed in it since it
                    // was made goes with it, unless it's kept as a kit first.
                    guard required || onMismatch == .prompt else { break }
                    guard cannotRecreate == nil else { return keepAsIs() }
                    let added = await lookForAdditions(in: name)
                    let reason: RebuildReason = required ? .required
                        : kitUpdateOnly ? .kitUpdate(KitStore.kitUpdateNote(kits: ownKits, applied: applied)) : .mounts
                    switch await confirmRebuild(name: name, killsRunning: existing.isRunning, reason: reason, added: added) {
                    case .no:
                        return keepAsIs()
                    case .rebuild:
                        break
                    case .keepAndRebuild(let changes):
                        do { try await captureChangesAsKit(changes, for: agent) } catch {
                            Log.error(.workspace, "couldn't keep what was added in '\(name)' as a kit: \(error.localizedDescription)")
                            keepAsIs()
                            throw error
                        }
                        kits = self.kits(for: agent, from: resolvedKits())
                        signature = configSignature(mounts: mounts, kits: kits, agent: agent)
                    }
                }
            }
            if let error: any Error = cannotRecreate ?? checkKitFormats(for: agent).map({ $0 as any Error }) {
                containers[agent] = existing
                containerPhases[agent] = existing.isRunning ? .running : .stopped
                refreshKitStartupIfNeeded(for: agent)
                refreshKitDrift(for: agent)
                throw error
            }
            await offerXcodeBeforeBuilding(name)
            await offerReadyMadeKits(kits)
            Log.info(.workspace, "rebuilding container '\(name)' (\(mounts.count) mounts, \(kits.count) kits, force=\(force))")
            beginBuilding(agent, .rebuilding, "Rebuilding \(name)…")
            do {
                built = try await SbxClient.shared.rebuild(workspace: workspace, agent: agent, name: name, mounts: mounts, kits: kits,
                                                           onProgress: buildProgress(for: agent))
            } catch {
                let error = LegacyKitsError.from(sbxError: error, kits: kits) ?? error
                containerPhases[agent] = .failed(error.localizedDescription)
                throw error
            }
        } else {
            if let error = checkKitFormats(for: agent) {
                containerPhases[agent] = .failed(error.localizedDescription)
                throw error
            }
            await offerXcodeBeforeBuilding(name)
            await offerReadyMadeKits(kits)
            Log.info(.workspace, "creating container '\(name)' for \(agent.rawValue) (\(mounts.count) mounts, \(kits.count) kits)")
            beginBuilding(agent, .creating, "Building \(name)…")
            do {
                built = try await SbxClient.shared.create(workspace: workspace, agent: agent, name: name, mounts: mounts, kits: kits,
                                                          onProgress: buildProgress(for: agent)) { [weak self] in
                    // Recorded once it exists: quitting during kit setup mustn't
                    // read as a changed config next time.
                    self?.recordSignature(signature, for: name)
                }
            } catch {
                let error = LegacyKitsError.from(sbxError: error, kits: kits) ?? error
                containerPhases[agent] = .failed(error.localizedDescription)
                throw error
            }
        }
        // A fresh container has exactly the configured kits; nothing left to ignore.
        state.ignoredKitDrift[name] = nil
        recordSignature(signature, for: name)
        // This root now has a created sandbox — track it (General list + default).
        RootFolderStore.ensureRegistered(workspace.rootURL.path)
        // Use the sandbox create/rebuild already returned rather than re-fetching
        // with another `sbx ls`: that extra call, spawned while `sbx create` is
        // still winding down, is the one whose termination delivery wedges and
        // hangs the launch (see SbxClient.run timeout note).
        containers[agent] = built
        containerPhases[agent] = built.isRunning ? .running : .stopped
        // Kits run their startup steps in the background after create returns
        // (the dispatcher waits on hosts, downloads binaries…) — start following
        // the log now so failures/warnings surface as they happen.
        refreshKitStartup(for: agent)
        refreshKitDrift(for: agent)
        await loadXcode(into: name)
    }

    /// Whether this folder's sandboxes get the Mac's Xcode; nil: not answered yet.
    var usesXcode: Bool? { config.usesXcode }

    /// Folder Settings ▸ Sandbox, or the question's answer: from the next sandbox made or rebuilt.
    func setUsesXcode(_ on: Bool) {
        guard on != config.usesXcode else { return }
        config.usesXcode = on
        saveConfig()
        objectWillChange.send()
        Log.info(.workspace, "this Mac's Xcode in its sandboxes → \(on)")
    }

    /// Whether to ask about Xcode: it's registered with sbx, and the folder
    /// hasn't answered (`WorkspaceConfig.usesXcode`).
    nonisolated static func shouldOfferXcode(registered: Set<String>, answer: Bool?) -> Bool {
        answer == nil && registered.contains(SbxClient.xcodeMCPServer)
    }

    /// The Xcode question being asked for a folder, and the folders answered
    /// Not Now since Sandshell started (as `kitOffersAsking`/`kitOffersPostponed`).
    private static var xcodeOffersAsking: [String: Task<Void, Never>] = [:]
    private static var xcodeOffersPostponed: Set<String> = []

    /// Before a sandbox is made or rebuilt: ask whether this folder's get the
    /// Mac's Xcode. Its own question, not one of the kits': what agents do
    /// with it happens on the Mac, outside the sandbox.
    private func offerXcodeBeforeBuilding(_ name: String) async {
        let root = workspace.rootURL.standardizedFileURL.path(percentEncoded: false)
        if let asking = Self.xcodeOffersAsking[root] { return await asking.value }
        guard config.usesXcode == nil, !Self.xcodeOffersPostponed.contains(root),
              !isClosed, !AutomatedRun.isActive, !AppDelegate.isHostingTests else { return }
        let task = Task { @MainActor in
            let registered = await SbxClient.shared.registeredMCPServers()
            guard Self.shouldOfferXcode(registered: registered, answer: self.config.usesXcode), !self.isClosed else { return }
            let answer = await Alerts.choose(
                "Let “\(name)” use this Mac’s Xcode?",
                "Its agents can then build, test and run projects in Xcode. That happens on this Mac, outside the sandbox."
                    + "\n\nThis is for every sandbox made or rebuilt for this folder. You can change it in Folder Settings ▸ Sandbox.",
                buttons: ["Allow Xcode", "Not Now", "Don’t Ask for This Folder"], style: .informational, in: nil)
            switch answer {
            case 0: self.setUsesXcode(true)
            case 2: self.setUsesXcode(false)
            default: Self.xcodeOffersPostponed.insert(root)
            }
        }
        Self.xcodeOffersAsking[root] = task
        defer { Self.xcodeOffersAsking[root] = nil }
        await task.value
    }

    /// The question about where kits come from, being asked (one, for every
    /// folder: it's sbx's setting), and whether it had a Not Now since
    /// Sandshell started.
    private static var kitSourceAsking: Task<Void, Never>?
    private static var kitSourcePostponed = false
    private static let kitSourceDeclinedKey = "kitSourceDeclined"

    /// Before a sandbox is made or rebuilt with `kits`: where sbx would build
    /// Sandshell's own on this Mac though they're published, because it takes
    /// kits only from Docker's addresses, ask to add Sandshell's. Not Now
    /// builds them here, as before.
    private func offerReadyMadeKits(_ kits: [String]) async {
        if let asking = Self.kitSourceAsking { return await asking.value }
        guard !isClosed, !AutomatedRun.isActive, !AppDelegate.isHostingTests, KitStore.buildsPublishedKits(kits) else { return }
        let task = Task { @MainActor in
            guard let sources = await SbxClient.shared.allowedKitSources() else { return }
            if !KitSources.allows(KitSources.sandshell, in: sources) {
                guard !Self.kitSourcePostponed, !UserDefaults.standard.bool(forKey: Self.kitSourceDeclinedKey), !self.isClosed else { return }
                let answer = await Alerts.choose(
                    "Download Sandshell’s kits ready-made?",
                    "A sandbox needs Sandshell’s kits for its chats. sbx only takes kits from Docker’s own addresses, so it would "
                        + "build them on this Mac: slower, and it fails where a download the build needs is blocked."
                        + "\n\nAllow adds \(KitSources.sandshell) to the kit sources sbx allows (\(KitSources.setting)), for every sandbox on this Mac.",
                    buttons: ["Allow", "Not Now", "Don’t Ask Again"], style: .informational, in: nil)
                switch answer {
                case 0:
                    do { try await SbxClient.shared.allowKits(from: KitSources.sandshell) } catch {
                        Self.kitSourcePostponed = true
                        Log.error(.workspace, "couldn't allow \(KitSources.sandshell): \(error.localizedDescription)")
                        Alerts.inform("Couldn’t allow Sandshell’s kits", error.localizedDescription
                            + "\n\nThey’re built on this Mac instead.", style: .warning)
                        return
                    }
                case 2:
                    UserDefaults.standard.set(true, forKey: Self.kitSourceDeclinedKey)
                    return
                default:
                    Self.kitSourcePostponed = true
                    return
                }
            }
            // Allowed now, or there was no reaching them when Sandshell started.
            await KitStore.checkPublishedKits()
        }
        Self.kitSourceAsking = task
        await task.value
        Self.kitSourceAsking = nil
    }

    /// Give a new sandbox the Mac's Xcode (`SbxClient.xcodeMCPServer`) when
    /// you've allowed it for this folder and it's registered with sbx, so its
    /// agents can build and test through it. A failed load is logged, never
    /// thrown: the sandbox is fine without it.
    private func loadXcode(into sandbox: String) async {
        let server = SbxClient.xcodeMCPServer
        guard config.usesXcode == true, await SbxClient.shared.registeredMCPServers().contains(server) else { return }
        do {
            try await SbxClient.shared.loadMCP(server: server, sandbox: sandbox)
            Log.info(.workspace, "loaded MCP server '\(server)' into '\(sandbox)'")
        } catch {
            Log.error(.workspace, "mcp load \(server) → '\(sandbox)' failed: \(error.localizedDescription)")
        }
    }

    /// A folder's answer is being asked for (one question, however many of
    /// its sandboxes are being created), by root path.
    private static var kitOffersAsking: [String: Task<Bool, Never>] = [:]
    /// Folders answered Not Now since Sandshell started: not asked again until it restarts.
    private static var kitOffersPostponed: Set<String> = []

    /// Before `sbx create`: ask whether this folder's sandboxes get the kits
    /// Sandshell offers every new one (`KitStore.kitsToOffer`). Add stores
    /// them in the folder's kits, and puts them in its other sandboxes too
    /// (`sbx kit add`); Don't Ask stores that. True when kits were added.
    private func offerKitsBeforeCreating(for agent: AgentKind) async -> Bool {
        let root = workspace.rootURL.standardizedFileURL.path(percentEncoded: false)
        if let asking = Self.kitOffersAsking[root] { return await asking.value }
        let offers = KitStore.kitsToOffer(configured: resolvedKits(), declined: config.declinedKitOffers ?? [],
                                             takesKits: KitStore.takesV3Kits(agent))
        guard !offers.isEmpty, !Self.kitOffersPostponed.contains(root),
              !isClosed, !AutomatedRun.isActive, !AppDelegate.isHostingTests else { return false }
        let task = Task { @MainActor in await self.askToAdd(offers, creating: containerName(for: agent), root: root) }
        Self.kitOffersAsking[root] = task
        defer { Self.kitOffersAsking[root] = nil }
        return await task.value
    }

    private func askToAdd(_ offers: [KitRef], creating name: String, root: String) async -> Bool {
        let names = offers.map { $0.displayName ?? $0.ref }
        let list = names.count == 1 ? names[0] : names.dropLast().joined(separator: ", ") + " and " + names.last!
        let what = offers.map { "• \($0.displayName ?? $0.ref): \($0.summary ?? "")" }.joined(separator: "\n")
        let answer = await Alerts.choose(
            "Add \(list) to “\(name)”?",
            what + "\n\nIt’s built into the sandbox, and this folder’s other sandboxes get it too. "
                + "You can turn it off in Folder Settings ▸ Kits.",
            buttons: ["Add \(list)", "Not Now", "Don’t Ask for This Folder"], style: .informational, in: nil)
        let refs = offers.map(\.ref)
        switch answer {
        case 0:
            Log.info(.workspace, "adding \(refs.joined(separator: ", ")) to \(root)'s sandboxes before creating \(name)")
            let previous = resolvedKits()
            storeKits(previous + refs)
            // Its other sandboxes get them in place, as a kit added in Settings does.
            for other in containers.keys where containerName(for: other) != name {
                runAction { @MainActor in
                    try await self.serializedBringUp(for: other, joinInflight: false) {
                        try await self.performKitAdd(refs, previousKits: previous, for: other)
                    }
                }
            }
            return true
        case 2:
            config.declinedKitOffers = (config.declinedKitOffers ?? []) + refs
            saveConfig()
        default:
            Self.kitOffersPostponed.insert(root)
        }
        return false
    }

    private func recordSignature(_ signature: String, for name: String) {
        state.appliedMountSignatures[name] = signature
        writeState()
    }

    // MARK: - Confirmation

    /// Why a sandbox is offered a rebuild: its mounts (or kits) changed, or
    /// only Sandshell's own kit is newer than the one it was made with.
    enum RebuildReason: Equatable {
        case mounts
        /// Only Sandshell's own kits are behind; what the question says about them.
        case kitUpdate(String)
        /// Its own kit is too old for its chats: rebuilt whatever the answer.
        case required
    }

    enum RebuildAnswer: Equatable {
        case no, rebuild
        case keepAndRebuild(SandboxChanges)
    }

    /// What was installed in `name` since it was made, before a rebuild that
    /// asks (it starts a stopped sandbox to look); nil in automated runs.
    private func lookForAdditions(in name: String) async -> Result<SandboxChanges, Error>? {
        guard !AutomatedRun.isActive, !isClosed else { return nil }
        do { return .success(try await SbxClient.shared.readChanges(inSandbox: name)) } catch {
            Log.info(.workspace, "couldn't check what was added in '\(name)': \(error.localizedDescription)")
            return .failure(error)
        }
    }

    /// The question before a rebuild that would kill running sessions or lose
    /// what was installed in the sandbox (`added`: offered as a kit first).
    private func confirmRebuild(name: String, killsRunning: Bool, reason: RebuildReason,
                                added: Result<SandboxChanges, Error>?) async -> RebuildAnswer {
        // The window it was for closed meanwhile: no question with nothing to
        // show it for (and no rebuild under another window's sessions).
        if isClosed, reason != .required {
            Log.info(.workspace, "not rebuilding “\(name)”: its window closed")
            return .no
        }
        if AutomatedRun.isActive {
            let ok = reason == .required || AutomatedRun.isScratch(workspace.rootURL)
            Log.info(.workspace, "automated run: \(ok ? "rebuilding" : "not rebuilding") “\(name)” (\(reason))")
            return ok ? .rebuild : .no
        }
        let changes: SandboxChanges? = if case .success(let found) = added, !found.isEmpty { found } else { nil }
        // Required, with nothing to keep: no question to answer.
        if reason == .required, changes == nil { return .rebuild }
        let ending = killsRunning ? " It stops and recreates the sandbox, ending any running sessions in it." : ""
        var title = "Rebuild “\(name)”?"
        var info: String
        switch reason {
        case .mounts:
            info = killsRunning
                ? "The workspace mounts changed. Rebuilding stops and recreates the container, ending any running sessions in it."
                : "The workspace mounts changed. Rebuilding recreates the container with the new mounts."
        case .kitUpdate(let note):
            title = "Rebuild “\(name)” with Sandshell's new kit?"
            info = "\(note) Rebuilding brings it up to date; your folder and conversations stay as they are.\(ending)"
        case .required:
            title = "Rebuilding “\(name)” with Sandshell's new kit"
            info = "This sandbox's kit is too old for its chats to start, so it's made again; your folder and conversations stay as they are.\(ending)"
        }
        switch added {
        case .success(let found) where !found.isEmpty:
            info += "\n\nAdded in it since it was made: \(found.summary). Keep them as a kit, so the new sandbox (and any later rebuild) has them too?"
            if !found.notes.isEmpty { info += "\n\nNot capturable: \(found.notes.prefix(4).joined(separator: "; "))" }
        case .success(let found):
            info += "\n\nNothing was added in it since it was made."
            if !found.notes.isEmpty { info += "\n\nNot capturable: \(found.notes.prefix(4).joined(separator: "; "))" }
        case .failure(let error):
            info += "\n\nCouldn't check what was added in it (\(error.localizedDescription)); anything installed inside it, and hosts allowed for it alone, are lost."
        case nil:
            info += " Anything installed inside the sandbox, and hosts allowed for it alone, are lost."
        }
        if case .kitUpdate = reason {
            info += "\n\nNot now: it keeps working as it is, and you're asked again the next time this window opens."
        }
        var buttons = changes == nil ? ["Rebuild"] : ["Keep as Kit & Rebuild", "Rebuild Without"]
        if reason != .required { buttons.append(reason == .mounts ? "Cancel" : "Not Now") }
        let answer = await Alerts.choose(title, info, buttons: buttons, in: nil)
        guard buttons.indices.contains(answer) else { return reason == .required ? .rebuild : .no }
        switch buttons[answer] {
        case "Keep as Kit & Rebuild": return changes.map(RebuildAnswer.keepAndRebuild) ?? .rebuild
        case "Rebuild", "Rebuild Without": return .rebuild
        default: return .no
        }
    }

    // MARK: - Persisting

    /// Write the folder's config (`config.json`) after a change to it.
    private func saveConfig() {
        do {
            try config.save(root: workspace.rootURL)
            store.saveFailureReported = false
        } catch {
            persistFailed("settings", error)
        }
    }

    /// Write the folder's session list (`state.json`); `saveState` also
    /// reloads the sidebar.
    private func writeState() {
        do {
            try state.save(root: workspace.rootURL)
            store.saveFailureReported = false
        } catch {
            persistFailed("session list", error)
        }
    }

    /// Log every failed write; tell the person once per folder until a write
    /// works again (not on each Stepper tick or synced theme change).
    private func persistFailed(_ what: String, _ error: any Error) {
        let reason = error.localizedDescription
        let root = workspace.rootURL
        Log.error(.workspace, "saving \(what) in \(root.path(percentEncoded: false)) failed: \(reason)")
        guard !store.saveFailureReported else { return }
        store.saveFailureReported = true
        // Named: it can come from background work in a window that isn't in
        // front, with other workspaces open.
        warn("Couldn’t save the \(what) for “\(root.lastPathComponent)”",
             "\(root.path(percentEncoded: false).tildeAbbreviated): \(reason)\n\n"
                + "Changes made now won’t be there after Sandshell restarts.")
    }

    /// A warning for the person, on the next turn: not from inside the SwiftUI
    /// action, binding or `onDisappear` (or the didSet) that ran into it.
    private func warn(_ title: String, _ info: String) {
        Task { Alerts.inform(title, info, style: .warning) }
    }

    // MARK: - Action plumbing

    /// `work` is `@MainActor`-isolated so the awaited body runs entirely on the
    /// main actor with no executor hop. (A non-isolated closure here hopped
    /// MainActor→generic→MainActor; on the create path — where `sbx create` leaves
    /// a child process running past `bringUpContainer`'s return — the hop back to
    /// the main actor never resumed, wedging the build with the spinner stuck on.)
    private func runAction(_ work: @escaping @MainActor () async throws -> Void) {
        busy = true
        Task { @MainActor in
            do {
                try await work()
                self.lastError = nil
            } catch {
                self.lastError = error.localizedDescription
                Log.error(.workspace, "workspace action failed: \(error.localizedDescription)")
            }
            self.busy = false
            self.activity = nil
        }
    }
}

/// Identifies what is selected in the sidebar. A single-case enum (rather than
/// a bare `UUID?`) deliberately — the sidebar no longer has folder rows to
/// select, but this leaves room for a future non-session selection (e.g. a
/// pinned filter) without another type change.
enum SidebarSelection: Equatable {
    case session(UUID)
}

/// Whether a session's agent is actively working or idle.
enum SessionStatus: Equatable { case working, ready }

/// Runtime transition produced by a transcript activity update.
struct SessionActivityTransition: Equatable {
    var finishedWork: Bool
    var workSeconds: TimeInterval
}

/// Live status + work-time for a session, derived from its agent transcript.
/// All per-session reactive state lives here — the single source of truth for
/// session live-ness, work status, timing, and unread indicator.
struct SessionRuntime: Equatable {
    var status: SessionStatus = .ready
    var workingSince: Date?
    /// Total of fully-completed working bursts; the current one adds on top (`liveWorkSeconds`).
    var workSecondsCompleted: TimeInterval = 0
    /// When the agent last wrote to its transcript (drives "2m ago").
    var lastActivityAt: Date?
    /// A live terminal is open for this session (drives bold name weight).
    var isLive: Bool = false
    /// The agent is waiting on the person (a question or a permission prompt).
    var isWaiting: Bool = false
    /// What it's waiting for, in the sidebar row's words ("permission to run
    /// swift test", "a question"; `WaitingFor`). Nil when not waiting.
    var waitingFor: String?
    /// What it asks, whole (the question, the permission's command): the
    /// sidebar card's box. Nil when not waiting, or when there's no more to it.
    var waitingAsk: String?
    /// The session's agent stopped and can't go on (a chat that isn't signed
    /// in, or whose agent exited): why, shown instead of "Ready".
    var stoppedReason: String?
    /// Session finished a working burst in the background; user hasn't looked.
    var isUnread: Bool = false
    /// Latest status Claude Code reported for this session (model, context,
    /// tokens, cost) via the Sandshell status feed. `nil` until the first report.
    var claudeStatus: ClaudeSessionStatus?
    /// How far a chat's running turn is through its plan (the row's "3/6");
    /// nil without one.
    var planProgress: PlanProgress?

    /// Real-time work total: completed bursts + elapsed in the current burst.
    /// Pass `at:` from a `TimelineView` context for SwiftUI; defaults to `Date.now`.
    func liveWorkSeconds(at now: Date = .now) -> TimeInterval {
        if status == .working, let since = workingSince {
            return workSecondsCompleted + now.timeIntervalSince(since)
        }
        return workSecondsCompleted
    }
}

/// Lifecycle phase of a workspace container — the single typed source of truth
/// covering creation, rebuild, running, stopped, and failure state.
enum ContainerPhase: Equatable {
    case absent       // not yet created (or removed)
    case creating     // sbx create in flight
    case rebuilding   // sbx remove + recreate in flight
    case running      // container exists and sbx reports it running
    case stopped      // container exists but is not running
    case failed(String) // last create/rebuild errored

    var isBuilding: Bool { self == .creating || self == .rebuilding }

    var displayLabel: String {
        switch self {
        case .absent:           "absent"
        case .creating:         "creating"
        case .rebuilding:       "rebuilding"
        case .running:          "running"
        case .stopped:          "stopped"
        case .failed(let msg):  "failed: \(msg.prefix(60))"
        }
    }
}

// MARK: - Folders & sessions

extension WorkspaceController {
    /// Folders in display order (the root folder sorts first).
    var folders: [Folder] {
        state.folders.sorted { $0.order < $1.order }
    }

    /// The workspace root folder row (always present).
    var rootFolder: Folder? { state.folders.first { $0.isRoot } }

    /// The folder's sessions, in every section.
    var sessions: [Session] { state.sessions }

    /// Sessions of a folder in display order.
    func sessions(in folderID: UUID) -> [Session] {
        state.sessions.filter { $0.folderID == folderID }.sorted { $0.order < $1.order }
    }

    func folder(id: UUID) -> Folder? { state.folders.first { $0.id == id } }
    func session(id: UUID) -> Session? { state.sessions.first { $0.id == id } }

    /// Sidebar display label for a folder: the root shows the workspace folder
    /// name; others show their relative path (head-truncated by the cell).
    func displayName(for folder: Folder) -> String {
        folder.isRoot ? workspace.rootURL.lastPathComponent : folder.relativePath
    }

    // MARK: Session runtime (status / work-time)

    func runtime(_ id: UUID) -> SessionRuntime? { runtimes[id] }

    /// The design session whose board is `folder`.
    func designSession(forBoard folder: URL) -> UUID? {
        let board = relativeBoard(folder)
        return sessions.first { $0.boards.contains(board) }?.id
    }

    /// A turn is running here, or a background task is.
    /// Only sessions still on the list: a closed one's runtime and tasks may
    /// not have heard it stop.
    var isAgentWorking: Bool {
        let open = Set(sessions.map(\.id))
        return runtimes.contains { open.contains($0.key) && SessionRowStatus.state(of: $0.value) == .working }
            || backgroundTasks.contains { open.contains($0.key) && $0.value.contains(where: \.isRunning) }
    }

    func backgroundTasks(_ id: UUID) -> [BackgroundTask] { backgroundTasks[id] ?? [] }
    func runningBackgroundTasks(_ id: UUID) -> Int { backgroundTasks[id]?.count(where: \.isRunning) ?? 0 }

    /// Ask a running sandbox what it is (cached; one probe at a time), once
    /// any session launching has its `sbx exec` in.
    func probeSandboxSystem(_ name: String) {
        guard sandboxSystems[name] == nil, !probingSandboxes.contains(name) else { return }
        probingSandboxes.insert(name)
        Task {
            await SbxClient.afterLaunches()
            let output = await SbxClient.shared.exec(inSandbox: name, script: SandboxSystem.probe)
            probingSandboxes.remove(name)
            if let output, let system = SandboxSystem(probeOutput: output) { sandboxSystems[name] = system }
        }
    }

    /// How `folder` is shared with `agent`'s sandbox: its real mounts once it
    /// exists, else what the workspace's mount policy will give it.
    func sandboxAccess(for folder: URL, agent: AgentKind) -> SandboxAccess {
        let name = containerName(for: agent)
        if containers[agent]?.isRunning == true { probeSandboxSystem(name) }
        return SandboxAccess(folder: folder, sandbox: name, mounts: sandboxMounts(agent), created: containers[agent] != nil,
                             system: sandboxSystems[name])
    }

    /// Where a session's folder is inside its sandbox: what its launch runs in.
    /// (A folder saved as /private/tmp/x is at /tmp/x in a sandbox that mounted that.)
    func sandboxWorkdir(_ workdir: String, agent: AgentKind) -> String {
        workdir.isEmpty ? workdir : SandboxAccess.sandboxPath(for: workdir, mounts: sandboxMounts(agent))
    }

    /// The agent's sandbox's mounts: its real ones once it exists, else the planned ones.
    private func sandboxMounts(_ agent: AgentKind) -> [SandboxAccess.Mount] {
        if let sandbox = containers[agent], !sandbox.workspaces.isEmpty {
            return sandbox.workspaces.map {
                let spec = MountSpec(spec: $0)
                return .init(path: spec.path.standardizedFileURL.path, readOnly: spec.readonly)
            }
        }
        return resolvedMounts().map { .init(path: $0.path.standardizedFileURL.path, readOnly: $0.readonly) }
    }

    /// The tail of a background command's output file, read inside its sandbox.
    func backgroundOutput(_ sessionID: UUID, _ task: BackgroundTask) async -> String? {
        guard let path = task.outputPath, let session = session(id: sessionID) else { return nil }
        if runsOnMac(session) { return await Self.tail(ofFile: path) }
        let name = containerName(for: session.containerAgentKind)
        guard let text = try? await SbxClient.shared.readFile(inSandbox: name, path: path) else { return nil }
        return text.count > 6000 ? "…" + String(text.suffix(6000)) : text
    }

    /// The last of a text file on this Mac (nil: it can't be read).
    nonisolated static func tail(ofFile path: String, characters: Int = 6000) async -> String? {
        await Task.detached(priority: .userInitiated) {
            guard let file = FileHandle(forReadingAtPath: path) else { return nil }
            defer { try? file.close() }
            let start = ((try? file.seekToEnd()) ?? 0).subtractingReportingOverflow(UInt64(characters * 4))
            let from = start.overflow ? 0 : start.partialValue
            guard (try? file.seek(toOffset: from)) != nil, let data = try? file.readToEnd() ?? Data() else { return nil }
            let text = String(decoding: data, as: UTF8.self)
            return from > 0 || text.count > characters ? "…" + String(text.suffix(characters)) : text
        }.value
    }

    /// A background task finished while the user was elsewhere: the row gets
    /// its unread dot, like a finished turn.
    func markBackgroundTaskSeenLater(_ id: UUID) {
        guard selection != .session(id), var rt = runtimes[id], !rt.isUnread else { return }
        rt.isUnread = true
        runtimes[id] = rt
    }

    func setBackgroundTasks(_ id: UUID, _ tasks: [BackgroundTask]) {
        guard backgroundTasks[id] != tasks else { return }
        backgroundTasks[id] = tasks.isEmpty ? nil : tasks
    }

    /// Whether a session has a live terminal (set by the detail pane).
    func isLive(_ id: UUID) -> Bool { runtimes[id]?.isLive ?? false }
    func setWaiting(_ id: UUID, _ waiting: Bool, for what: String? = nil, ask: String? = nil) {
        var rt = runtimes[id] ?? SessionRuntime()
        let what = waiting ? what : nil, ask = waiting ? ask : nil
        guard rt.isWaiting != waiting || rt.waitingFor != what || rt.waitingAsk != ask else { return }
        rt.isWaiting = waiting
        rt.waitingFor = what
        rt.waitingAsk = ask
        runtimes[id] = rt
    }

    /// A chat's running turn moved on through its plan (nil: none, or the turn ended).
    func setPlanProgress(_ id: UUID, _ progress: PlanProgress?) {
        guard runtimes[id]?.planProgress != progress else { return }
        var rt = runtimes[id] ?? SessionRuntime()
        rt.planProgress = progress
        runtimes[id] = rt
    }

    #if DEBUG
    /// Self-tests: put a session's row in a state without running anything.
    func debugSetRuntime(_ id: UUID, _ runtime: SessionRuntime?) {
        runtimes[id] = runtime
    }
    #endif

    func setStopped(_ id: UUID, _ reason: String?) {
        var rt = runtimes[id] ?? SessionRuntime()
        guard rt.stoppedReason != reason else { return }
        rt.stoppedReason = reason
        if reason != nil { rt.status = .ready; rt.workingSince = nil }
        runtimes[id] = rt
    }

    /// A pane started launching a session: it's used now (see `addSession`).
    func markLaunched(_ id: UUID) { store.markLaunched(id) }

    func setLive(_ id: UUID, _ live: Bool) {
        if live { markLaunched(id) }
        var rt = runtimes[id] ?? SessionRuntime()
        guard rt.isLive != live else { return }
        rt.isLive = live
        runtimes[id] = rt
        // A remote session, or one just deleted (gone from the list before its
        // chat closes): Remote Control lets go of its chat and stops listing it.
        if session(id: id)?.isRemote != false { RemoteHub.shared.setNeedsRefresh() }
        // A live terminal means sbx exec succeeded → container is running.
        // (The sandbox it runs in: a shell in Claude's sandbox is Claude's.)
        if live, let session = session(id: id), !runsOnMac(session),
           containerPhases[session.containerAgentKind]?.isBuilding != true {
            containerPhases[session.containerAgentKind] = .running
        }
    }

    /// Report whether a session's agent is currently working (from transcript
    /// activity). Tracks the current working burst for the live timer and
    /// maintains the unread flag in the session's `SessionRuntime`.
    @discardableResult
    func reportActivity(_ id: UUID, working: Bool, lastWrite: Date? = nil,
                        at now: Date) -> SessionActivityTransition {
        var rt = runtimes[id] ?? SessionRuntime()
        let wasWorking = rt.status == .working
        if let lastWrite { rt.lastActivityAt = lastWrite }
        if working {
            rt.isUnread = false  // clear dot while actively working; re-flags on completion
            if rt.workingSince == nil { rt.workingSince = now }
            rt.status = .working
            // Claude titles a conversation early in its first turn, and a
            // first turn can run long (messages sent meanwhile join it): look
            // for the title while it works too, not only when it ends.
            if Self.shouldLookForTitle(lastLook: titleLooks[id], now: now),
               session(id: id)?.generatedName == nil {
                titleLooks[id] = now
                adoptGeneratedName(id)
            }
        } else {
            if rt.status == .working, let since = rt.workingSince {
                // Bank the completed burst so the next one adds on top.
                rt.workSecondsCompleted += now.timeIntervalSince(since)
            }
            rt.status = .ready
            rt.workingSince = nil
            titleLooks[id] = nil
            // Flag unread only if the session finished in the background.
            if selection != .session(id) { rt.isUnread = true }
            // Remember when, for the list's order and "Xm ago" after a relaunch
            // (once per finished turn, not on every poll).
            if wasWorking, let idx = state.sessions.firstIndex(where: { $0.id == id }) {
                state.sessions[idx].lastActiveAt = rt.lastActivityAt ?? now
                writeState()
                adoptGeneratedName(id)
            }
        }
        if runtimes[id] != rt { runtimes[id] = rt }   // publish only on change
        return SessionActivityTransition(finishedWork: wasWorking && !working,
                                         workSeconds: rt.liveWorkSeconds(at: now))
    }

    /// All sessions, where the person has them or most-recently-active first
    /// (`SidebarSorting`), each followed by its forks — the sidebar's list
    /// (`SessionOrder`). By activity, it falls back to `createdAt` until a
    /// session has any real activity (the last turn's time persists in
    /// `Session.lastActiveAt`). Not
    /// re-derived on every runtime tick from the caller's side (see
    /// `SidebarListController.runtimesChanged`) — only when a session is
    /// created/closed or transitions working↔ready — so rows don't jump around
    /// while a timer or "Xm ago" label is merely ticking in place.
    var orderedSessions: [Session] {
        let byID = Dictionary(state.sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return sessionOrder.compactMap { byID[$0.id] }
    }

    /// `orderedSessions` as ids, with which of them are forks nested under
    /// their group's top session.
    var sessionOrder: [SessionOrder.Entry] {
        // By activity: whatever needs the person first, then what's working, then the rest.
        SessionOrder.arrange(sessions, lastActivity: sortKey,
                             rank: { [runtimes] in SessionRowStatus.rank(runtimes[$0.id]) }, byPlace: !SidebarSorting.byActivity)
    }

    /// Sessions dragged in the sidebar: they and their forks go before
    /// `before`, else after `after`.
    func moveSessions(_ ids: [UUID], before: UUID?, after: UUID?) {
        let moved = SessionOrder.moving(ids, before: before, after: after, in: state.sessions)
        guard moved != state.sessions else { return }
        state.sessions = moved
        saveState()
    }

    /// Every session has its place in the list: a new one's is on top.
    private func placeSessions() {
        let placed = SessionOrder.placed(state.sessions, lastActivity: sortKey)
        if placed != state.sessions { state.sessions = placed }
    }

    private func sortKey(_ session: Session) -> Date {
        max(runtimes[session.id]?.lastActivityAt ?? .distantPast, session.lastActiveAt ?? .distantPast,
            session.createdAt)
    }

    /// When the session's agent last wrote: this run's activity, else the last
    /// turn before (`Session.lastActiveAt`). Nil if it never has.
    func lastActivity(_ id: UUID) -> Date? {
        runtimes[id]?.lastActivityAt ?? session(id: id)?.lastActiveAt
    }

    /// Cycle the selection to the next (`+1`) / previous (`-1`) of `ids` (the
    /// sessions the sidebar lists, in its order).
    func selectAdjacentSession(_ delta: Int, in ids: [UUID]) {
        let current: UUID? = if case let .session(id) = selection { id } else { nil }
        guard let next = Self.adjacentSession(to: current, in: ids, delta) else { return }
        selection = .session(next)
    }

    /// The session `delta` places after `current` in `ids`, wrapping around;
    /// from none (or one not in `ids`), the first (forward) or last (back).
    static func adjacentSession(to current: UUID?, in ids: [UUID], _ delta: Int) -> UUID? {
        guard !ids.isEmpty else { return nil }
        guard let current, let index = ids.firstIndex(of: current) else { return delta >= 0 ? ids.first : ids.last }
        let count = ids.count
        return ids[((index + delta) % count + count) % count]
    }

    var expandedFolderIDs: Set<UUID> { Set(state.expandedFolderIDs) }

    /// Persist expansion only — not a structural change, so it must NOT bump
    /// `revision` (which would reload the outline mid-interaction).
    func setFolder(_ id: UUID, expanded: Bool) {
        var ids = Set(state.expandedFolderIDs)
        if expanded { ids.insert(id) } else { ids.remove(id) }
        state.expandedFolderIDs = Array(ids)
        writeState()
    }

    /// Persist a structural change and signal the sidebar to reload.
    private func saveState() {
        placeSessions()
        revision += 1
        writeState()
        watchBoards()
    }

    /// Host URL for a folder (the workspace root itself for the root folder).
    func folderURL(for folder: Folder) -> URL {
        folder.isRoot ? workspace.rootURL
            : workspace.rootURL.appending(path: folder.relativePath, directoryHint: .isDirectory)
    }

    /// Container-side workdir for a folder (mounts land at the host path).
    private func workdir(for folder: Folder) -> String {
        folderURL(for: folder).path
    }

    // MARK: Folder ops

    /// Make `name` a filesystem-safe relative path that is unique within root.
    /// Single-segment input only (the inline "New Folder" rename); slashes are
    /// flattened to `-`. Use `addExistingFolder` to register nested folders.
    private func uniqueRelativePath(from name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var base = trimmed.replacing("/", with: "-")
        while base.hasPrefix(".") { base.removeFirst() }
        if base.isEmpty { base = "New Folder" }
        let existing = Set(state.folders.map { $0.relativePath })
        let fm = FileManager.default
        func taken(_ n: String) -> Bool {
            existing.contains(n) || fm.fileExists(atPath: workspace.rootURL.appending(path: n).path)
        }
        guard taken(base) else { return base }
        var i = 2
        while taken("\(base) \(i)") { i += 1 }
        return "\(base) \(i)"
    }

    private func nextFolderOrder() -> Int { (state.folders.map(\.order).max() ?? -1) + 1 }

    /// Create a new (single-segment) subfolder under the root and add its row.
    @discardableResult
    func addFolder(name: String) -> Folder? {
        let relativePath = uniqueRelativePath(from: name)
        let dir = workspace.rootURL.appending(path: relativePath, directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            Log.error(.workspace, "addFolder failed: \(error.localizedDescription)")
            warn("Couldn’t create “\(relativePath)”", error.localizedDescription)
            return nil
        }
        return registerFolder(relativePath: relativePath)
    }

    /// "Add Folder…": pick an existing folder inside the workspace and add it.
    func chooseExistingFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = workspace.rootURL
        panel.prompt = "Add Folder"
        panel.message = "Choose a folder inside \(workspace.rootURL.lastPathComponent)."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        addExistingFolder(at: url)
    }

    /// Register an existing directory (possibly nested) as a folder row. Returns
    /// nil if the directory is not under the workspace root or is already a row.
    @discardableResult
    func addExistingFolder(at url: URL) -> Folder? {
        let rootPath = workspace.rootURL.standardizedFileURL.path
        let target = url.standardizedFileURL.path
        guard target != rootPath else { return rootFolder }   // the root is already a row
        guard target.hasPrefix(rootPath + "/") else {
            let name = workspace.rootURL.lastPathComponent
            warn("Folders must live inside “\(name)”", "“\(url.lastPathComponent)” isn’t in \(name). Choose a folder inside it.")
            return nil
        }
        let relativePath = String(target.dropFirst(rootPath.count + 1))
        if let existing = state.folders.first(where: { $0.relativePath == relativePath }) {
            return existing
        }
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return registerFolder(relativePath: relativePath)
    }

    private func registerFolder(relativePath: String) -> Folder {
        let folder = Folder(relativePath: relativePath, order: nextFolderOrder())
        state.folders.append(folder)
        state.expandedFolderIDs.append(folder.id)   // start expanded so "New Session" shows
        saveState()
        return folder
    }

    /// Rename a folder on disk and update the rows nested in it and the
    /// workdirs (and Claude conversations) of the sessions working in it. The
    /// root folder is not renameable (its name is the workspace root). Throws
    /// when the move on disk fails; a name it rejects outright changes nothing.
    func renameFolder(_ id: UUID, to newName: String) throws {
        guard let idx = state.folders.firstIndex(where: { $0.id == id }) else { return }
        let old = state.folders[idx]
        guard !old.isRoot else { return }
        // No-op when the field commits unchanged (end-editing fires regardless).
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != old.relativePath else { return }
        // Rename within the same parent directory (single-segment rename).
        let parent = (old.relativePath as NSString).deletingLastPathComponent
        var leaf = trimmed.replacing("/", with: "-")
        while leaf.hasPrefix(".") { leaf.removeFirst() }
        let newRelative = parent.isEmpty ? leaf : "\(parent)/\(leaf)"
        guard newRelative != old.relativePath else { return }
        let src = workspace.rootURL.appending(path: old.relativePath, directoryHint: .isDirectory)
        let dst = workspace.rootURL.appending(path: newRelative, directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(
                at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: src.path) {
                try FileManager.default.moveItem(at: src, to: dst)
            } else {
                try FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true)
            }
        } catch {
            Log.error(.workspace, "renameFolder failed: \(error.localizedDescription)")
            throw error
        }
        // Claude files conversations by their cwd: take those of the sessions
        // working in the folder (open, or closed here and reopenable) along —
        // except a running session's, which its agent keeps writing under the
        // cwd it started in: its next launch takes that one (`settleConversation`).
        let workdirs = Set((state.sessions + recentlyClosed).map(\.workdir) + [src.path])
        let running = runningSessionIDs()
        // (In every account's folder a section here keeps them in.)
        for claudeHome in ((state.sessions + recentlyClosed).map(conversationHome(of:)) + [home]).uniqued() {
            TranscriptReader.moveClaudeProjects(workdirs.compactMap { from in
                Session.workdir(from, movedFrom: src.path, to: dst.path).map { (from, $0) }
            }, home: claudeHome, keeping: Set(state.sessions.filter { running.contains($0.id) }.compactMap(\.transcriptID)))
        }
        // Rows nested in it, and sessions working in it or below, follow it.
        state.moveFolder(id, to: newRelative, root: workspace.rootURL, running: running)
        for i in recentlyClosed.indices {
            if let moved = Session.workdir(recentlyClosed[i].workdir, movedFrom: src.path, to: dst.path) {
                recentlyClosed[i].workdir = moved
            }
        }
        saveState()
    }

    /// Sessions running in any window on the folder.
    private func runningSessionIDs() -> Set<UUID> {
        Set(([self] + store.others(than: self)).flatMap { window in
            window.runtimes.filter { $0.value.isLive }.map(\.key)
        })
    }

    /// A session about to launch whose folder moved while it last ran (its
    /// agent filed the conversation under the old cwd), or which moved to
    /// another account's section: it starts in the new one now, so take the
    /// conversation there first (or resuming finds nothing).
    func settleConversation(_ id: UUID) {
        guard let idx = state.sessions.firstIndex(where: { $0.id == id }),
              state.sessions[idx].transcriptWorkdir != nil || state.sessions[idx].transcriptPlace != nil else { return }
        let session = state.sessions[idx]
        if let tid = session.transcriptID {
            // (One that couldn't be moved is still there: the next launch tries again.)
            guard TranscriptReader.moveClaudeConversation(
                tid, from: session.conversationWorkdir, to: session.workdir,
                home: conversationHome(of: session), toHome: claudeHome(of: place(of: session))) else { return }
        }
        state.sessions[idx].transcriptWorkdir = nil
        state.sessions[idx].transcriptPlace = nil
        saveState()
    }

    /// Remove a folder from the sidebar (the directory stays on disk). The root
    /// folder cannot be removed.
    func hideFolder(_ id: UUID) {
        guard folder(id: id)?.isRoot != true else { return }
        removeFolders([id])
    }

    /// Move a folder's directory to the Trash, then remove it from the sidebar
    /// (with the rows nested in it: their directories went too, and the next
    /// open would recreate them empty). The root folder cannot be trashed. When
    /// the Trash refuses it, say why and keep the rows (it's still on disk).
    func trashFolder(_ id: UUID) {
        guard let folder = folder(id: id), !folder.isRoot else { return }
        let dir = folderURL(for: folder)
        let rows = [id] + state.folders(nestedIn: id).map(\.id)
        // Already gone from disk (deleted in Finder): just drop its rows.
        guard FileManager.default.fileExists(atPath: dir.path(percentEncoded: false)) else { return removeFolders(rows) }
        do {
            try FileManager.default.trashItem(at: dir, resultingItemURL: nil)
        } catch {
            Log.error(.workspace, "trashFolder failed: \(error.localizedDescription)")
            warn("Couldn’t move “\(displayName(for: folder))” to the Trash", error.localizedDescription)
            return
        }
        removeFolders(rows)
    }

    /// Drop folder rows and their sessions from the sidebar.
    private func removeFolders(_ ids: [UUID]) {
        let ids = Set(ids)
        state.sessions.removeAll { ids.contains($0.folderID) }
        state.folders.removeAll { ids.contains($0.id) }
        clearSelectionIfGone()
        saveState()
    }

    // MARK: Session ops

    private func nextSessionOrder(in folderID: UUID) -> Int {
        (state.sessions.filter { $0.folderID == folderID }.map(\.order).max() ?? -1) + 1
    }

    /// Default name for a fresh session, e.g. "New Claude Session". A shell
    /// attached to another agent's sandbox reads "Shell in Claude", etc.
    static func defaultSessionName(for agent: AgentKind, containerAgent: AgentKind? = nil) -> String {
        Session.defaultName(for: agent, containerAgent: containerAgent)
    }

    /// The default names before agents had brand spellings (the raw id,
    /// capitalized: "New Docker-Agent Session", "New Opencode Session").
    private static func legacyDefaultSessionName(for agent: AgentKind, containerAgent: AgentKind? = nil) -> String {
        Session.legacyDefaultName(for: agent, containerAgent: containerAgent)
    }

    /// Add a session, or reuse an existing **pristine** one (same project +
    /// agent + container, never used: still showing its default name and not
    /// manually renamed) so repeatedly asking for a new session doesn't pile up
    /// duplicates. Pass an explicit `name` to always create. `containerAgent`
    /// (when it differs from `agent`) attaches this session to another agent's
    /// sandbox — e.g. a shell inside the claude/codex container.
    @discardableResult
    /// `makeWorkdir`: a new session's own folder (the Chats window's scratch
    /// folder), made only when a new one is (not when a pristine one is reused).
    func addSession(folderID: UUID, agent: AgentKind, name: String? = nil,
                    containerAgent: AgentKind? = nil, chat: Bool = false, place asked: AgentPlace? = nil,
                    makeWorkdir: (() -> String?)? = nil) -> Session? {
        guard let folder = folder(id: folderID) else { return nil }
        let place = asked ?? self.place(for: agent, chat: chat)
        // Normalize away a no-op override so it doesn't split reuse buckets.
        let override = (containerAgent == agent) ? nil : containerAgent
        let defaultName = Self.defaultSessionName(for: agent, containerAgent: override)
        let defaultNames: Set = [defaultName, Self.legacyDefaultSessionName(for: agent, containerAgent: override)]
        if name == nil,
           let index = state.sessions.firstIndex(where: {
               $0.folderID == folderID && $0.agent == agent && self.place(of: $0) == place
                   && $0.containerAgent == override && defaultNames.contains($0.name) && $0.isChat == chat
                   // (Prompts no longer rename it: nothing asked, not a fork.)
                   && $0.firstPrompt == nil && $0.generatedName == nil && !$0.isFork
                   // Never launched, here or in another window on the folder
                   // (shells keep their default name).
                   && runtimes[$0.id] == nil && !store.launched.contains($0.id)
           }) {
            // Reuse the pristine "New … Session" (no prompts yet), under today's spelling.
            if state.sessions[index].name != defaultName {
                state.sessions[index].name = defaultName
                saveState()
            }
            return state.sessions[index]
        }
        var session = Session(
            folderID: folderID,
            agent: agent,
            name: name ?? defaultName,
            order: nextSessionOrder(in: folderID),
            workdir: makeWorkdir?() ?? workdir(for: folder),
            containerAgent: override,
            isChat: chat)
        session.place = place
        SbxClient.sessionCreated(session.id)
        state.sessions.append(session)
        addSection(place)
        saveState()
        return session
    }

    /// Where a new session goes: the picked one's section, or — when `agent`
    /// can't run there (a Codex chat on this Mac) — the sandbox.
    func place(for agent: AgentKind, chat: Bool) -> AgentPlace {
        let place = currentPlace
        return isChats || Self.canRun(agent, chat: chat, in: place) ? place : .sandbox
    }

    /// ⌘N: new session in the current context. Same folder + same agent as the
    /// selected session; falls back to the selected/first folder's primary agent.
    @discardableResult
    func newSessionInCurrentContext() -> Session? {
        let folderID: UUID
        let agent: AgentKind
        var containerAgent: AgentKind? = nil
        if case .session(let id) = selection, let s = session(id: id) {
            folderID = s.folderID; agent = s.agent; containerAgent = s.containerAgent
        } else {
            guard let first = folders.first else { return nil }
            folderID = first.id; agent = primaryAgent
        }
        setFolder(folderID, expanded: true)
        // Chat is the default for agents that have one; the pane's switch flips
        // it. (On this Mac only Claude chats: another agent stays a terminal there.)
        let here = currentPlace
        let chat = containerAgent == nil && SbxCommand.supportsACP(agent)
            && (Self.canRun(agent, chat: true, in: here) || !Self.canRun(agent, chat: false, in: here))
        guard let s = addSession(folderID: folderID, agent: agent,
                                 containerAgent: containerAgent, chat: chat, makeWorkdir: newChatsWorkdir) else { return nil }
        selection = .session(s.id)
        return s
    }

    /// Fork a chat at one of its replies: a copy of its Claude transcript up to
    /// and including the line holding `replyText`, under a new session id, opened
    /// as a new chat that resumes from there. Nil if the reply can't be found.
    @discardableResult
    func forkChat(_ id: UUID, upTo replyText: String) -> Session? {
        guard let source = session(id: id), source.agent == .claude, let tid = source.transcriptID,
              let url = TranscriptReader.transcriptURL(agent: .claude, workdir: source.conversationWorkdir,
                                                       home: conversationHome(of: source), id: tid),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let newID = UUID().uuidString.lowercased()
        guard let copy = ClaudeTranscriptTail.fork(text, upTo: replyText, newID: newID) else { return nil }
        // Filed under the cwd the fork runs in (its folder's), which needn't be
        // where the source's conversation is (a session in a subdirectory, or
        // one that ran on while its folder moved).
        guard let folder = folder(id: source.folderID) else { return nil }
        let forkFolder = TranscriptReader.claudeProjectFolder(for: workdir(for: folder), home: claudeHome(of: place(of: source)))
        let forkURL = forkFolder.appending(path: "\(newID).jsonl")
        guard (try? FileManager.default.createDirectory(at: forkFolder, withIntermediateDirectories: true)) != nil,
              (try? copy.text.write(to: forkURL, atomically: true, encoding: .utf8)) != nil else { return nil }
        // Named by its own first prompt; until then "Fork of <source>" (this
        // spelling once the source is gone).
        let sourceName = displayName(of: source)
        var fork = Session.fork(of: source, name: "Fork of \(sourceName)", order: nextSessionOrder(in: source.folderID),
                                workdir: workdir(for: folder), at: .now)
        fork.transcriptID = newID
        fork.place = place(of: source)
        state.sessions.append(fork)
        saveState()
        selection = .session(fork.id)
        Log.info(.workspace, "forked chat “\(sourceName)” at \(copy.cut + 1) of \(copy.lines) transcript lines → \(newID)")
        return fork
    }

    /// ⌃⌘N: new native chat (Claude unless another ACP agent is asked for) in
    /// the selected session's folder (else the first folder), selected right
    /// away. The chat runs in that agent's own sandbox.
    @discardableResult
    func newChatInCurrentContext(agent: AgentKind = .claude, place: AgentPlace? = nil) -> Session? {
        guard SbxCommand.supportsACP(agent) else { return nil }
        let folderID: UUID
        if case .session(let id) = selection, let s = session(id: id) {
            folderID = s.folderID
        } else if let first = folders.first {
            folderID = first.id
        } else {
            return nil
        }
        guard let s = addSession(folderID: folderID, agent: agent, chat: true, place: place, makeWorkdir: newChatsWorkdir) else { return nil }
        selection = .session(s.id)
        return s
    }

    /// In the Chats window, a new session's folder: a scratch folder of its own
    /// (nil elsewhere: its folder's).
    var newChatsWorkdir: (() -> String?)? {
        guard isChats else { return nil }
        return { ChatsHome.makeScratchFolder().map(SetupWizardView.plainPath) }
    }

    /// A design session: a Claude chat with a new Canvas board of its own
    /// (`Session.board`), which opens beside it. Nil without a folder.
    @discardableResult
    func newDesignSession(place: AgentPlace? = nil) -> Session? {
        let folderID: UUID
        if case .session(let id) = selection, let s = session(id: id) {
            folderID = s.folderID
        } else if let first = folders.first {
            folderID = first.id
        } else {
            return nil
        }
        let relative: String
        do {
            relative = try CanvasBoard.create(root: rootURL).relative
        } catch {
            lastError = "Couldn’t make a board in .sandshell/canvas: \(error.localizedDescription)"
            return nil
        }
        guard var s = addSession(folderID: folderID, agent: .claude, name: "New Design", chat: true, place: place),
              let index = state.sessions.firstIndex(where: { $0.id == s.id }) else { return nil }
        s.board = relative
        s.designColor = nextDesignColor()
        state.sessions[index].board = relative
        state.sessions[index].designColor = s.designColor
        saveState()
        selection = .session(s.id)
        return s
    }

    /// The board a session has with nothing on it yet.
    func blankBoard(of id: UUID) -> URL? {
        session(id: id)?.boards.last(where: isEmptyBoard).flatMap(boardFolder)
    }

    /// Give a session a board of its own; its folder. Nil if one couldn't be made.
    /// `besides`: the blank one it has stays.
    func addBoard(to id: UUID, besidesBlank besides: Bool = false) -> URL? {
        guard state.sessions.contains(where: { $0.id == id }) else { return nil }
        do {
            let made = try CanvasBoard.create(root: rootURL, session: id)
            own(made.relative, by: id, besidesBlank: besides)
            saveState()
            return made.folder
        } catch {
            lastError = "Couldn’t make a board in .sandshell/canvas: \(error.localizedDescription)"
            return nil
        }
    }

    /// Make a board the chat drew on (`folder`, in this workspace's
    /// `.sandshell/canvas`) one of its own. False if it's another session's.
    /// `quietly`: a chat with no canvas open yet gets its row, not a pane.
    func adoptBoard(_ folder: URL, for id: UUID, quietly: Bool = false) -> Bool {
        guard state.sessions.contains(where: { $0.id == id }),
              designSession(forBoard: folder).map({ $0 == id }) ?? true else { return false }
        own(relativeBoard(folder), by: id, quietly: quietly)
        saveState()
        return true
    }

    /// `board` is this session's, after the ones it has; it takes the place
    /// of one nothing was ever drawn on. The first one is open.
    private func own(_ board: String, by id: UUID, quietly: Bool = false, besidesBlank: Bool = false) {
        guard let index = state.sessions.firstIndex(where: { $0.id == id }) else { return }
        var session = state.sessions[index]
        guard !session.boards.contains(board) else { return }
        let empty = besidesBlank ? [] : session.boards.filter { boardFolder($0) == nil || isEmptyBoard($0) }
        session.boards.removeAll { empty.contains($0) }
        session.boards.append(board)
        if let place = session.openCanvases.firstIndex(where: { empty.contains($0.board) }) {
            session.openCanvases[place] = CanvasRef(board: board)
            session.openCanvases.removeAll { empty.contains($0.board) }
        } else if session.boards.count == 1, !(quietly && session.openCanvases.contains { $0.browser != nil }) {
            if quietly, session.openCanvases.isEmpty { session.boardHidden = true }
            session.openCanvases.append(CanvasRef(board: board))
        }
        if session.designColor == nil { session.designColor = nextDesignColor() }
        state.sessions[index] = session
    }

    /// A board's folder as sessions keep it: relative to the workspace root.
    func relativeBoard(_ folder: URL) -> String { ".sandshell/canvas/\(folder.lastPathComponent)" }

    // MARK: A chat's canvases

    /// The canvases to show beside a chat now (none while they're put away),
    /// but for boards that are gone; a board once (it goes page to page).
    func shownCanvases(of id: UUID) -> [CanvasRef] {
        guard let session = session(id: id), !session.boardHidden else { return [] }
        var boards = Set<String>()
        return session.openCanvases.filter { ref in
            if let browser = ref.browser { browsers[id]?.contains { $0.id == browser } == true }
            else { boardFolder(ref.board) != nil && boards.insert(ref.board).inserted }
        }
    }

    /// The color that ties a chat to what's beside it: its design color, which
    /// a chat with a browser gets too.
    func pairTint(of session: Session) -> DesignColor? {
        session.designTint ?? (browsers[session.id]?.isEmpty == false ? session.designColor ?? .fallback(for: session.id) : nil)
    }

    /// The folder's browsers changed (`BrowserHub`). One that closed goes from
    /// beside its chat.
    func setBrowsers(_ now: [UUID: [BrowserSummary]]) {
        guard now != browsers else { return }
        browsers = now
        for session in state.sessions {
            let gone = session.openCanvases.filter { ref in ref.browser.map { id in now[session.id]?.contains { $0.id == id } != true } ?? false }
            for ref in gone { closeCanvas(ref, in: session.id) }
        }
    }

    /// Show a browser beside its chat, in place of one open there: a page that
    /// opens others doesn't add a pane for each.
    func showBrowser(_ browser: UUID, in id: UUID) {
        guard browsers[id]?.contains(where: { $0.id == browser }) == true else { return }
        if session(id: id)?.designColor == nil {
            let color = nextDesignColor()
            changeCanvases(of: id) { $0.designColor = color }
        }
        let ref = CanvasRef(browser: browser), open = shownCanvases(of: id)
        guard !open.contains(ref) else { return }
        if let there = open.last(where: { $0.browser != nil }) { replaceCanvas(there, with: ref, in: id) } else { openCanvas(ref, in: id, alone: false) }
    }

    /// The canvases listed under a chat: its boards, each one canvas however
    /// many pages it has, the last changed first, then any not its own it has
    /// open, and a board with nothing on it yet while that's open.
    func canvasList(of session: Session) -> [CanvasSummary] {
        let own = CanvasSummary.boards(session.boards.flatMap { canvases[$0] ?? [] })
        let visiting = session.openCanvases.filter { $0.browser == nil && !session.boards.contains($0.board) }.map(\.board)
        let guests = CanvasSummary.boards(visiting.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
            .flatMap { canvases[$0] ?? [] })
        let blank = session.openCanvases.filter { canvases[$0.board]?.isEmpty == true }.map {
            CanvasSummary(ref: $0, title: "Canvas", options: 0, chosen: nil, updated: nil)
        }
        // Named in an order that holds still (an edit doesn't hand "Home 2" to
        // the other one), listed with the newest first.
        let all = own + blank + guests
        let named = zip(all, all.map(\.title).numbered).map { $0.titled($1) }
        return named[own.count..<(own.count + blank.count)]
            + named[..<own.count].sorted { ($0.updated ?? .distantPast) > ($1.updated ?? .distantPast) }
            + named[(own.count + blank.count)...]
    }

    /// What an app beside a chat is called: everywhere the same, and no two alike.
    func appName(_ ref: CanvasRef, of id: UUID) -> String? {
        if let browser = ref.browser { return browsers[id]?.first { $0.id == browser }?.title }
        return session(id: id).flatMap { canvasList(of: $0).first { $0.ref.matches(ref) }?.title }
    }

    /// Show a canvas beside a chat: after the ones open, or (`alone`) instead
    /// of them.
    /// A board already open goes to the page asked for, in its place: a board
    /// is one canvas, however many pages it has.
    func openCanvas(_ ref: CanvasRef, in id: UUID, alone: Bool) {
        changeCanvases(of: id) { session in
            var open = session.boardHidden || alone ? [] : session.openCanvases
            if ref.browser == nil, let i = open.firstIndex(where: { $0.browser == nil && $0.board == ref.board }) {
                if ref.page != nil { open[i] = ref }
            } else if !open.contains(where: { $0.matches(ref) }) {
                open.append(ref)
            }
            session.openCanvases = open
            session.boardHidden = false
        }
    }

    /// Take a canvas from beside a chat. Its last one is put away instead, so
    /// Show Apps brings it back.
    func closeCanvas(_ ref: CanvasRef, in id: UUID) {
        changeCanvases(of: id) { session in
            let left = session.openCanvases.filter { !$0.matches(ref) }
            // (A browser isn't what that brings back.)
            if left.isEmpty, session.isDesign { session.boardHidden = true }
            if !left.isEmpty || !session.isDesign || ref.browser != nil { session.openCanvases = left }
        }
    }

    /// One of a chat's open canvases went to another (a link, ⌥⌘]).
    func replaceCanvas(_ old: CanvasRef, with new: CanvasRef, in id: UUID) {
        changeCanvases(of: id) { session in
            guard let i = session.openCanvases.firstIndex(of: old) ?? session.openCanvases.firstIndex(where: { $0.matches(old) })
            else { return }
            session.openCanvases[i] = new
            var seen = Set<CanvasRef>()
            session.openCanvases.removeAll { !seen.insert($0).inserted }
            session.boardHidden = false
        }
    }

    private func changeCanvases(of id: UUID, _ change: (inout Session) -> Void) {
        guard let index = state.sessions.firstIndex(where: { $0.id == id }) else { return }
        var session = state.sessions[index]
        change(&session)
        guard session != state.sessions[index] else { return }
        state.sessions[index] = session
        saveState()
    }

    /// A board's canvases, from its board.json (none: empty, or unreadable).
    private func readCanvases(_ board: String) -> [CanvasSummary] {
        guard let folder = boardFolder(board), case .success(let loaded) = CanvasBoard.load(folder: folder) else { return [] }
        return CanvasSummary.list(of: loaded, at: board)
    }

    /// The color a new design session gets: the one fewest others have.
    private func nextDesignColor() -> DesignColor {
        DesignColor.next(after: state.sessions.compactMap(pairTint))
    }

    /// Pick a session's color and icon (its badge in the sidebar); nil: its agent's.
    func setLook(_ id: UUID, color: DesignColor?, icon: SessionIcon?) {
        guard let index = state.sessions.firstIndex(where: { $0.id == id }),
              state.sessions[index].designColor != color || state.sessions[index].icon != icon else { return }
        state.sessions[index].designColor = color
        state.sessions[index].icon = icon
        saveState()
    }

    /// Put a chat's canvases away, or bring the same ones back. Panes follow (`PaneTreeController`).
    /// "Hide Apps", or "Show Apps" while a chat's canvases and browsers are
    /// away (nil: it has none).
    func appsTitle(of id: UUID) -> String? {
        guard let session = session(id: id) else { return nil }
        if !shownCanvases(of: id).isEmpty { return "Hide Apps" }
        return session.isDesign || !session.openCanvases.isEmpty || browsers[id]?.isEmpty == false ? "Show Apps" : nil
    }

    /// Fold a session's name in the sidebar over what's under it, or unfold it.
    func setFolded(_ id: UUID, _ folded: Bool) {
        guard let index = state.sessions.firstIndex(where: { $0.id == id }), state.sessions[index].isFolded != folded else { return }
        state.sessions[index].isFolded = folded
        saveState()
    }

    func setBoardHidden(_ id: UUID, _ hidden: Bool) {
        guard let index = state.sessions.firstIndex(where: { $0.id == id }),
              state.sessions[index].isDesign || !state.sessions[index].openCanvases.isEmpty,
              state.sessions[index].boardHidden != hidden else { return }
        state.sessions[index].boardHidden = hidden
        saveState()
    }

    /// Watch every chat's boards: a write there is the agent drawing, and may
    /// change what canvases there are.
    private func watchBoards() {
        guard !isClosed else { return }
        let boards = Set(state.sessions.flatMap { $0.boards + $0.openCanvases.filter { $0.browser == nil }.map(\.board) })
        var read = canvases
        defer { if read != canvases { canvases = read } }
        for gone in boardWatchers.keys where !boards.contains(gone) {
            boardWatchers.removeValue(forKey: gone)?.stop()
            boardWrites[gone] = nil
            read[gone] = nil
        }
        for board in boards where boardWatchers[board] == nil {
            let path = rootURL.appending(path: board, directoryHint: .isDirectory).path(percentEncoded: false)
            guard FileManager.default.fileExists(atPath: path) else { continue }
            read[board] = readCanvases(board)
            boardWatchers[board] = FileWatcher(path: path, latency: 0.3) { [weak self] in
                guard let self else { return }
                self.boardWrites[board] = .now
                // Half written: what there was stays, until it reads again.
                let now = self.readCanvases(board)
                if !now.isEmpty || self.isEmptyBoard(board), now != self.canvases[board] { self.canvases[board] = now }
                self.updateDrawing()
            }
        }
    }

    /// Who's drawing now (`isDrawing`), for the marks and seams.
    private func updateDrawing(at now: Date = .now) {
        var drawing = Set<UUID>(), drawn = Set<CanvasRef>()
        for s in state.sessions {
            let rt = runtimes[s.id]
            let working = rt.map { SessionRowStatus.state(of: $0) == .working } ?? false
            for board in s.boards {
                guard let written = boardWrites[board],
                      Self.isDrawing(written: written, workingSince: rt?.workingSince, working: working, now: now) else { continue }
                drawing.insert(s.id)
                // The page whose files changed last is the one being drawn.
                let latest = canvases[board]?.max { ($0.updated ?? .distantPast) < ($1.updated ?? .distantPast) }
                if let latest { drawn.insert(latest.ref) }
            }
        }
        if drawing != drawingSessions { drawingSessions = drawing }
        if drawn != drawingCanvases { drawingCanvases = drawn }
        // Old writes no one is drawing from: stop ticking for them.
        boardWrites = boardWrites.filter { now.timeIntervalSince($0.value) < Self.drawingWindow }
    }

    #if DEBUG
    /// Tests: the clock's tick at `now` (it only runs for a window).
    func debugTickDrawing(at now: Date) { updateDrawing(at: now) }
    #endif

    /// The longest a turn reads as drawing after its last write to the board.
    nonisolated static let drawingWindow: TimeInterval = 120

    /// A board written moments ago, or written during the turn still running
    /// (and not too long ago), is being drawn.
    nonisolated static func isDrawing(written: Date, workingSince: Date?, working: Bool, now: Date) -> Bool {
        let age = now.timeIntervalSince(written)
        if age < 3 { return true }
        guard working, age < drawingWindow, let since = workingSince else { return false }
        return written >= since
    }

    /// A session's board folder (nil without one, or with one that's gone).
    func boardFolder(of session: Session) -> URL? { session.board.flatMap(boardFolder) }

    /// A board's folder, from its path in the workspace (nil: it's gone).
    func boardFolder(_ board: String) -> URL? {
        let folder = rootURL.appending(path: board, directoryHint: .isDirectory)
        return FileManager.default.fileExists(atPath: folder.appending(path: CanvasBoard.fileName).path(percentEncoded: false))
            ? folder : nil
    }

    /// A board that reads, with nothing on it.
    private func isEmptyBoard(_ board: String) -> Bool {
        guard let folder = boardFolder(board), case .success(let loaded) = CanvasBoard.load(folder: folder) else { return false }
        return loaded.artboards.isEmpty
    }

    /// A prompt was sent in a session (seen in its chat or its agent's
    /// transcript): the first one names it (`Session.firstPrompt`), until the
    /// agent titles it or the person renames it. Called with every prompt; only
    /// the first changes anything.
    func autoName(_ id: UUID, from prompt: String) {
        guard let idx = state.sessions.firstIndex(where: { $0.id == id }),
              state.sessions[idx].recordPrompt(prompt) else { return }
        saveState()
    }

    /// What a session is called (`Session.displayName`; a fork's source looked
    /// up here).
    func displayName(of session: Session) -> String {
        session.displayName { id in state.sessions.first { $0.id == id } }
    }

    /// `displayName(of:)` by id; nil when there's no such session.
    func displayName(_ id: UUID) -> String? {
        session(id: id).map(displayName(of:))
    }

    /// How often a working, untitled session's transcript is read for one.
    nonisolated static let titleLookInterval: TimeInterval = 15

    /// Look for a working session's title now: at the start of its work, then
    /// every `titleLookInterval`.
    nonisolated static func shouldLookForTitle(lastLook: Date?, now: Date) -> Bool {
        guard let lastLook else { return true }
        return now.timeIntervalSince(lastLook) >= titleLookInterval
    }

    /// Claude titles a conversation during its first turn (an `ai-title` line
    /// in its transcript): while it works and once a turn has finished, take
    /// that title, once. Other agents have none: their first prompt stands.
    func adoptGeneratedName(_ id: UUID) {
        guard let s = session(id: id), s.generatedName == nil, s.agent == .claude, let tid = s.transcriptID,
              let url = TranscriptReader.transcriptURL(agent: .claude, workdir: s.conversationWorkdir,
                                                       home: conversationHome(of: s), id: tid) else { return }
        Task { [weak self] in
            let title = await Task.detached(priority: .utility) { ClaudeTranscriptTail.title(at: url) }.value
            guard let self, let title,
                  let idx = self.state.sessions.firstIndex(where: { $0.id == id }),
                  self.state.sessions[idx].transcriptID == tid,
                  self.state.sessions[idx].adoptGeneratedName(title) else { return }
            self.saveState()
        }
    }

    /// Create a session that resumes a past conversation (from the History
    /// browser). Uses the conversation's own cwd as the workdir so the agent can
    /// resume it, and carries its transcript id. The caller selects it (→ resume).
    @discardableResult
    func restoreSession(_ record: ConversationRecord, into preferredFolder: UUID?) -> Session? {
        // Route to the folder that owns the conversation's cwd, so the restored
        // session lands in the right place regardless of where History was opened
        // from; fall back to the preferred/first folder.
        let target = folderForCwd(record.cwd) ?? preferredFolder ?? folders.first?.id
        guard let target, let folder = folder(id: target) else { return nil }
        var session = Session(
            folderID: target,
            agent: record.agent,
            name: record.title,
            order: nextSessionOrder(in: target),
            workdir: record.cwd ?? workdir(for: folder),
            transcriptID: record.id,
            // A conversation from a chat (or the Claude app) comes back as one.
            isChat: SbxCommand.supportsACP(record.agent)
                && TranscriptReader.startedAsChat(at: record.url, agent: record.agent))
        SbxClient.sessionCreated(session.id)
        // Its title is its first prompt; Claude's own title for it, if it has one, wins.
        session.firstPrompt = record.title
        let place = place(restoring: record)
        session.place = place
        // Kept where this section's Claude doesn't look (this Mac's own): its
        // first launch takes it along (`settleConversation`).
        if record.agent == .claude, !keeps(record, in: place), keeps(record, in: .mac) { session.transcriptPlace = .mac }
        state.sessions.append(session)
        addSection(place)
        saveState()
        adoptGeneratedName(session.id)
        return session
    }

    /// The section a past conversation comes back in: one whose Claude keeps
    /// conversations where this one is (the current one's, if it does).
    private func place(restoring record: ConversationRecord) -> AgentPlace {
        let wanted = place(for: record.agent, chat: SbxCommand.supportsACP(record.agent))
        guard record.agent == .claude else { return wanted }
        // (Never a section on this Mac the folder doesn't have: nobody asked to run it outside the sandbox.)
        return ([wanted, defaultPlace] + places + (isChats ? [.mac] : [.sandbox]))
            .first { keeps(record, in: $0) } ?? wanted
    }

    /// Whether `place`'s Claude keeps its conversations where this one is.
    private func keeps(_ record: ConversationRecord, in place: AgentPlace) -> Bool {
        let claude = claudeHome(of: place).appending(path: ".claude", directoryHint: .isDirectory)
        return record.url.standardizedFileURL.path(percentEncoded: false)
            .hasPrefix(claude.standardizedFileURL.path(percentEncoded: false))
    }

    /// The folder that contains `cwd` (its own dir or a subdir). Prefers the
    /// deepest (most specific) match so a subfolder wins over the root.
    func folderForCwd(_ cwd: String?) -> UUID? {
        guard let cwd else { return nil }
        return folders
            .filter { cwd == workdir(for: $0) || cwd.hasPrefix(workdir(for: $0) + "/") }
            .max { workdir(for: $0).count < workdir(for: $1).count }?.id
    }

    /// Record the agent conversation id a session is running as, so re-activating
    /// it later can resume that history.
    func setTranscriptID(_ id: UUID, _ transcriptID: String) {
        guard let idx = state.sessions.firstIndex(where: { $0.id == id }),
              state.sessions[idx].transcriptID != transcriptID else { return }
        state.sessions[idx].transcriptID = transcriptID
        saveState()
    }

    /// Turn Remote Control on or off for a session (devices see it while its chat runs).
    func setRemote(_ id: UUID, _ on: Bool) {
        guard let idx = state.sessions.firstIndex(where: { $0.id == id }),
              state.sessions[idx].isRemote != on else { return }
        state.sessions[idx].isRemote = on
        saveState()
        RemoteHub.shared.setNeedsRefresh()
    }

    /// Sessions with Remote Control on.
    var remoteSessions: [Session] { sessions.filter(\.isRemote) }

    /// Switch a session between the terminal and the native chat view. The
    /// detail pane tears down the old surface and resumes the same conversation.
    func setChat(_ id: UUID, _ chat: Bool) {
        guard let idx = state.sessions.firstIndex(where: { $0.id == id }),
              state.sessions[idx].isChat != chat else { return }
        state.sessions[idx].isChat = chat
        saveState()
    }

    /// Clear a session's stored history id (e.g. after the user opts to start
    /// fresh because the prior transcript is gone).
    func clearTranscriptID(_ id: UUID) {
        guard let idx = state.sessions.firstIndex(where: { $0.id == id }),
              state.sessions[idx].transcriptID != nil else { return }
        state.sessions[idx].transcriptID = nil
        saveState()
    }

    func closeSession(_ id: UUID) {
        guard let index = state.sessions.firstIndex(where: { $0.id == id }) else { return }
        let closed = state.sessions.remove(at: index)
        // A chat's scratch folder nothing was made in goes with it (Reopen makes it again).
        if isChats { ChatsHome.removeIfEmpty(closed.workdir) }
        recentlyClosed.append(closed)
        if recentlyClosed.count > 20 { ComposerDrafts.forget(recentlyClosed.removeFirst().id) }
        clearSelectionIfGone()
        saveState()
        // Undo puts it back where it was (it resumes its conversation when shown).
        undoManager?.registerUndo(withTarget: self) { controller in
            MainActor.assumeIsolated { _ = controller.reopenSession(closed, at: index) }
        }
        // Undoing a reopen closes it: then this is what Redo reopens.
        undoManager?.setActionName(undoManager?.isUndoing == true ? "Reopen Closed Session" : "Close Session")
    }

    /// Close several at once: one undo puts them all back.
    func closeSessions(_ ids: [UUID]) {
        guard ids.count > 1 else { return ids.first.map(closeSession) ?? () }
        undoManager?.beginUndoGrouping()
        for id in ids { closeSession(id) }
        undoManager?.setActionName("Close Sessions")
        undoManager?.endUndoGrouping()
    }

    /// Session ▸ Rename: the person's name sticks (prompts no longer rename it).
    /// Empty puts automatic naming back.
    func renameSession(_ id: UUID, to name: String) {
        guard let idx = state.sessions.firstIndex(where: { $0.id == id }) else { return }
        let old = state.sessions[idx]
        guard let renamed = old.renamed(to: name) else { return }
        state.sessions[idx] = renamed
        saveState()
        undoManager?.registerUndo(withTarget: self) { controller in
            MainActor.assumeIsolated {
                controller.renameSession(id, to: old.isNamedByUser ? old.name : "")
                if !old.isNamedByUser, let i = controller.state.sessions.firstIndex(where: { $0.id == id }) {
                    controller.state.sessions[i].name = old.name
                    controller.saveState()
                }
            }
        }
        undoManager?.setActionName("Rename Session")
    }


    /// File ▸ Reopen Closed Session (⇧⌘T): the last one closed, selected.
    @discardableResult
    func reopenLastClosed() -> Session? {
        while let last = recentlyClosed.popLast() {
            if session(id: last.id) == nil { return reopenSession(last, at: 0) }
        }
        return nil
    }

    @discardableResult
    private func reopenSession(_ session: Session, at index: Int) -> Session? {
        guard self.session(id: session.id) == nil else { return nil }
        // The copy kept for Reopen Closed follows folder renames (an undo's doesn't).
        var restored = recentlyClosed.last { $0.id == session.id } ?? session
        recentlyClosed.removeAll { $0.id == session.id }
        // Its empty scratch folder went when it closed: make it again.
        if ChatsHome.isScratch(restored.workdir) {
            try? FileManager.default.createDirectory(atPath: restored.workdir, withIntermediateDirectories: true)
        }
        // Its folder went meanwhile: the root folder holds it.
        if folder(id: restored.folderID) == nil, let root = folders.first { restored.folderID = root.id }
        // Its directory went too (renamed, trashed): it works in its folder's.
        if !FileManager.default.fileExists(atPath: restored.workdir), let folder = folder(id: restored.folderID) {
            restored.workdir = workdir(for: folder)
        }
        state.sessions.insert(restored, at: min(index, state.sessions.count))
        saveState()
        selection = .session(restored.id)
        undoManager?.registerUndo(withTarget: self) { controller in
            MainActor.assumeIsolated { controller.closeSession(restored.id) }
        }
        // Undoing a close reopens it: then this is what Redo closes.
        undoManager?.setActionName(undoManager?.isUndoing == true ? "Close Session" : "Reopen Closed Session")
        return restored
    }

    private func clearSelectionIfGone() {
        switch selection {
        case let .session(id) where session(id: id) == nil: selection = nil
        default: break
        }
    }
}
