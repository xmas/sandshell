import AppKit
import Combine
import GhosttyTerminal
import SwiftUI

@MainActor
private final class TerminalRuntimeController {
    private struct AgentActivityWatch {
        var startedAt = Date.now
        var containerName: String?
        var baselineExecIDs: Set<String>?
        /// Finds the terminal's own exec among the sandbox's (nil: they
        /// couldn't be listed before the launch).
        var execFinder: LaunchExecFinder?
        var execID: String?
        /// When its exec was found, and last asked whether it still runs.
        var execClaimedAt: Date?
        var execPolledAt: Date?
        /// The log says the terminal's exec wasn't found (once).
        var loggedExecNotFound = false
        var transcriptURL: URL?
        var transcriptMTime: Date?
        var transcriptReadOffset: Int = 0   // bytes consumed; avoids re-reading whole file each tick
        var cachedLastRole: String?         // Codex: last response_item role for quiet-state rechecks
        var latestPrompt: String?
    }

    private let controller: WorkspaceController
    private let isTerminalAlive: (UUID) -> Bool
    private let isSessionVisible: (UUID) -> Bool
    private let onTerminalDidExit: (UUID) -> Void

    private var activityWatches: [UUID: AgentActivityWatch] = [:]
    private var claimedTranscripts: Set<URL> = []
    private var watchTasks: [UUID: Task<Void, Never>] = [:]
    private var exited: Set<UUID> = []

    init(controller: WorkspaceController,
         isTerminalAlive: @escaping (UUID) -> Bool,
         isSessionVisible: @escaping (UUID) -> Bool,
         onTerminalDidExit: @escaping (UUID) -> Void) {
        self.controller = controller
        self.isTerminalAlive = isTerminalAlive
        self.isSessionVisible = isSessionVisible
        self.onTerminalDidExit = onTerminalDidExit
    }

    func isExited(_ id: UUID) -> Bool { exited.contains(id) }

    func resetExit(_ id: UUID) {
        exited.remove(id)
    }

    /// Closed sessions' exits are forgotten: one reopened (undo) starts anew.
    func forgetExits(except existing: Set<UUID>) {
        exited.formIntersection(existing)
    }

    /// The sandbox's execs right before a launch: its own is among the new ones.
    func prepareLaunch(_ id: UUID, containerName: String) async {
        let baselineExecIDs = await SbxClient.shared.activeExecIDs(containerName: containerName)
        updateActivityWatch(id) {
            $0.containerName = containerName
            $0.baselineExecIDs = baselineExecIDs
        }
    }

    func terminalStarted(_ id: UUID) {
        resetExit(id)
        controller.setLive(id, true)
    }

    func terminalRemoved(_ id: UUID) {
        // Gone mid-turn, it won't say it stopped (as a closed chat doesn't): left
        // working, it kept KeepAwake holding the Mac awake.
        if controller.runtime(id)?.status == .working { _ = controller.reportActivity(id, working: false, at: .now) }
        controller.setLive(id, false)
        controller.clearClaudeStatus(id)
        releaseTranscript(id)
    }

    func terminalDidExit(_ id: UUID) {
        SbxClient.launchSettled(id)
        guard !exited.contains(id) else { return }
        exited.insert(id)
        controller.reportActivity(id, working: false, at: .now)
        onTerminalDidExit(id)
    }

    func startTracking(_ session: Session, resumeID: String?, launchTag: String) {
        let id = session.id
        // Its own exec carries the launch's tag; any there before it isn't it.
        updateActivityWatch(id) { watch in
            watch.execFinder = watch.baselineExecIDs.map { LaunchExecFinder(tag: launchTag, baseline: $0) }
        }
        if let rid = resumeID, activityWatches[id]?.transcriptURL == nil,
           let url = TranscriptReader.transcriptURL(
                agent: session.agent, workdir: session.workdir,
                home: controller.launchHome(for: session), id: rid) {
            updateActivityWatch(id) { $0.transcriptURL = url }
            claimedTranscripts.insert(url)
        }
        watchAgentActivity(session)
    }

    func stopAll() {
        for id in Array(watchTasks.keys) { releaseTranscript(id) }
    }

    private func watchAgentActivity(_ session: Session) {
        let id = session.id
        watchTasks[id]?.cancel()
        let start = Date.now
        updateActivityWatch(id) { $0.startedAt = start }
        // Released (or the window closed) during an await: stop there, before
        // touching the watch or the window's surfaces again.
        watchTasks[id] = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self, self.isTerminalAlive(id),
                      let s = self.controller.session(id: id) else { return }
                // A Claude account of the workspace's own: its transcripts are in its folder.
                let home = self.controller.launchHome(for: s)
                await self.pollExecLifecycle(id)
                guard !Task.isCancelled else { return }
                if self.exited.contains(id) { continue }
                if self.activityWatches[id]?.transcriptURL == nil {
                    // (Its folder may have moved since it started: the agent files under the old cwd.)
                    let agent = s.agent, workdir = s.conversationWorkdir
                    let claimed = self.claimedTranscripts
                    let startedAt = self.activityWatches[id]?.startedAt ?? start
                    let url = await Task.detached(priority: .utility) {
                        TranscriptReader.transcriptURL(
                            agent: agent, workdir: workdir, home: home,
                            since: startedAt, excluding: claimed)
                    }.value
                    guard !Task.isCancelled else { return }
                    if let url {
                        self.updateActivityWatch(id) {
                            $0.transcriptURL = url
                            $0.transcriptReadOffset = 0
                            $0.cachedLastRole = nil
                        }
                        self.claimedTranscripts.insert(url)
                        if let transcriptID = TranscriptReader.transcriptID(at: url, agent: agent) {
                            self.controller.setTranscriptID(id, transcriptID)
                        }
                    }
                }
                guard let watch = self.activityWatches[id],
                      let url = watch.transcriptURL else { continue }
                let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate
                let mayChangeWithoutWrite = TranscriptReader.liveStateMayChangeWithoutFileWrite(agent: s.agent)
                let recheckQuietState = mayChangeWithoutWrite
                    && self.controller.runtime(id)?.status == .working

                if let mtime, watch.transcriptMTime == mtime {
                    // File unchanged. For Codex while working: re-evaluate the time-based window
                    // using the cached last role — no file read needed.
                    if recheckQuietState, let lastRole = watch.cachedLastRole {
                        let recentlyWritten = Date.now.timeIntervalSince(mtime) < 10
                        let working = lastRole == "user" || (lastRole != "assistant" && recentlyWritten)
                        let transition = self.controller.reportActivity(id, working: working,
                                                                        lastWrite: mtime, at: .now)
                        if transition.finishedWork,
                           let s = self.controller.session(id: id),
                           !self.isSessionVisible(id) {
                            NotificationManager.shared.sendWorkComplete(
                                sessionID: id,
                                agentName: s.agent.displayName,
                                sessionName: self.controller.displayName(of: s),
                                lastPrompt: self.activityWatches[id]?.latestPrompt,
                                workSeconds: transition.workSeconds,
                                workdir: s.workdir)
                        }
                    }
                    continue
                }
                self.updateActivityWatch(id) { $0.transcriptMTime = mtime }

                // Incremental read: parse only bytes appended since the last tick.
                let readOffset = self.activityWatches[id]?.transcriptReadOffset ?? 0
                let urlCapture = url
                let incResult = await Task.detached(priority: .utility) {
                    TranscriptReader.incrementalLiveState(in: urlCapture, fromOffset: readOffset)
                }.value
                guard !Task.isCancelled else { return }
                guard let result = incResult else { continue }
                self.updateActivityWatch(id) {
                    $0.transcriptReadOffset = result.newOffset
                    if let role = result.lastRole { $0.cachedLastRole = role }
                }
                let state = result.liveState
                let transition = self.controller.reportActivity(id, working: state.working,
                                                                lastWrite: mtime, at: .now)
                if let prompt = state.latestPrompt {
                    self.controller.autoName(id, from: prompt)
                    self.updateActivityWatch(id) { $0.latestPrompt = prompt }
                }
                if transition.finishedWork,
                   let s = self.controller.session(id: id),
                   !self.isSessionVisible(id) {
                    NotificationManager.shared.sendWorkComplete(
                        sessionID: id,
                        agentName: s.agent.displayName,
                        sessionName: self.controller.displayName(of: s),
                        lastPrompt: self.activityWatches[id]?.latestPrompt,
                        workSeconds: transition.workSeconds,
                        workdir: s.workdir)
                }
            }
        }
    }

    private func pollExecLifecycle(_ id: UUID) async {
        guard let watch = activityWatches[id],
              let containerName = watch.containerName,
              !exited.contains(id) else { return }

        if let execID = watch.execID {
            // A curl to the sbx socket a terminal a second: soon after, then less often.
            guard ExecPollSchedule.isDue(claimedAt: watch.execClaimedAt ?? watch.startedAt, lastPoll: watch.execPolledAt)
            else { return }
            updateActivityWatch(id) { $0.execPolledAt = .now }
            guard let state = await SbxClient.shared.inspectExecLifecycle(id: execID),
                  !state.running, !Task.isCancelled else { return }
            return execExited(id, execID: execID, state: state)
        }

        guard var finder = watch.execFinder,
              let active = await SbxClient.shared.activeExecIDs(containerName: containerName),
              !Task.isCancelled else { return }
        // Not another terminal's: the sandbox's other sessions, reaps and log
        // reads start execs too.
        let others = Set(activityWatches.filter { $0.key != id }.compactMap(\.value.execID))
        var inspections: [String: SbxClient.ExecLifecycleState] = [:]
        for candidate in finder.toInspect(active: active, others: others) {
            inspections[candidate] = await SbxClient.shared.inspectExecLifecycle(id: candidate)
        }
        guard !Task.isCancelled else { return }
        let claim = finder.claim(active: active, others: others, inspections: inspections)
        updateActivityWatch(id) {
            $0.execFinder = finder
            $0.execID = claim?.id
            if claim != nil { $0.execClaimedAt = .now }
        }
        guard let claim else {
            // Its exit then shows only when its PTY closes: say why, once.
            if !watch.loggedExecNotFound, Date.now.timeIntervalSince(watch.startedAt) > 15 {
                updateActivityWatch(id) { $0.loggedExecNotFound = true }
                let left = finder.candidates(active: active, others: others).count
                let why = finder.sawCommands ? "none of the sandbox's new execs carries its launch tag"
                    : "sbx doesn't say what execs run, and \(left) new one(s) may be it"
                Log.info(.workspace, "session \(id): its sbx exec isn't found after 15 s: \(why)")
            }
            return
        }
        Log.info(.workspace, "session \(id) attached to sbx exec \(claim.id)")
        SbxClient.launchSettled(id)
        if !claim.state.running { execExited(id, execID: claim.id, state: claim.state) }
    }

    private func execExited(_ id: UUID, execID: String, state: SbxClient.ExecLifecycleState) {
        Log.info(.workspace, "session \(id) sbx exec \(execID) exited with \(state.exitCode ?? 0)")
        terminalDidExit(id)
    }

    private func updateActivityWatch(_ id: UUID, _ apply: (inout AgentActivityWatch) -> Void) {
        var watch = activityWatches[id] ?? AgentActivityWatch()
        apply(&watch)
        activityWatches[id] = watch
    }

    private func releaseTranscript(_ id: UUID) {
        watchTasks[id]?.cancel()
        watchTasks[id] = nil
        if let url = activityWatches[id]?.transcriptURL { claimedTranscripts.remove(url) }
        activityWatches[id] = nil
    }
}

/// What's waiting for a session's chat to open, in two parts that never mix:
/// a message to send, and text and files for the composer, where they wait
/// for the person to look them over (nothing there goes on its own).
struct ChatDraft {
    /// Text and files gathered from every draft that came in.
    struct Part: Equatable {
        var text = ""
        var urls: [URL] = []
        /// Pasted images and the like, which a message queued in an earlier
        /// chat can carry.
        var attachments: [ChatAttachment] = []

        var isEmpty: Bool { text.isEmpty && urls.isEmpty && attachments.isEmpty }

        /// The texts are joined, a paragraph apart; the files are added.
        mutating func add(text more: String, urls moreURLs: [URL] = [], attachments moreAttachments: [ChatAttachment] = []) {
            text = [text, more].filter { !$0.isEmpty }.joined(separator: "\n\n")
            urls += moreURLs
            attachments += moreAttachments
        }
    }

    /// Sent as one message as soon as the chat is up: asks, "send now"
    /// requests, a message queued in the session's last chat.
    var message = Part()
    /// Put in the composer: files dropped on the session, text to edit first.
    var composer = Part()

    /// Another draft while the chat starts: a message joins the message, the
    /// rest the composer.
    mutating func add(text: String, urls: [URL], send: Bool) {
        if send { message.add(text: text, urls: urls) } else { composer.add(text: text, urls: urls) }
    }

    /// The message a closing chat had queued behind its turn: it goes first,
    /// ahead of anything asked since.
    mutating func putFirst(text: String, attachments: [ChatAttachment]) {
        var first = Part(text: text, attachments: attachments)
        first.add(text: message.text, urls: message.urls, attachments: message.attachments)
        message = first
    }
}

/// A window's live session surfaces (terminals, chats, launches, drafts and
/// the activity watcher), shared by its panes — so a session keeps running
/// when it moves between panes, and each session runs once per window.
@MainActor
final class SessionSurfaces {
    let controller: WorkspaceController
    var terminals: [UUID: TerminalSession] = [:]
    var chats: [UUID: ChatSessionView] = [:]
    var drafts: [UUID: ChatDraft] = [:]
    /// Sessions starting. That's using them, for every window on the folder:
    /// "+ New …" there mustn't hand one out as unused.
    var pending: Set<UUID> = [] {
        didSet { for id in pending.subtracting(oldValue) { controller.markLaunched(id) } }
    }
    /// A closed chat's process tag, when it isn't the session's own (a warm
    /// spare's): reaped before the session launches again.
    var leftoverProcesses: [UUID: String] = [:]
    /// Sessions whose sandbox couldn't be brought up, with why: not retried
    /// until the user says so (a refresh used to relaunch — and fail — forever).
    var launchFailures: [UUID: String] = [:]
    /// Sessions whose history is gone and the person chose not to start anew
    /// (asked once; Try Again asks again).
    var declinedRestores: Set<UUID> = []
    /// The window closed: launches still waiting on a sandbox start nothing.
    var isTornDown = false
    var searchWindows: [UUID: TerminalSearchWindowController] = [:]
    /// The pane showing the session, if any (set by the pane tree): a session's
    /// own buttons and links act there, whichever pane launched it.
    var paneShowing: (UUID) -> TerminalStackController? = { _ in nil }
    /// Whether some pane is showing the session.
    func isShown(_ id: UUID) -> Bool { paneShowing(id) != nil }
    /// Whether the person can see the session now: the app is active, a pane
    /// shows it, and its window is on screen — not minimized, on another Space
    /// or covered by another window. Otherwise news of it is a notification.
    func isVisible(_ id: UUID) -> Bool {
        guard NSApp.isActive, let window = paneShowing(id)?.viewIfLoaded?.window else { return false }
        return window.isKeyWindow
            || (window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible))
    }
    /// A terminal's process exited (routed to the pane showing it).
    var onTerminalExit: (UUID) -> Void = { _ in }
    /// A chat's agent exited on its own (routed to the pane showing it).
    var onChatAgentExit: (UUID) -> Void = { _ in }
    /// A session's terminal or chat is up (or failed to start): every pane
    /// showing it shows it now.
    var onLaunched: (UUID) -> Void = { _ in }
    /// A chat's history is in, or its turn ended: it may have drawn on a board.
    var onChatSettled: (UUID) -> Void = { _ in }
    /// When each chat was last reconnected without being asked (at most once a minute).
    var lastAutoReconnect: [UUID: Date] = [:]

    // Weak: a watch or monitor task still in an await can outlive the window.
    fileprivate lazy var runtime = TerminalRuntimeController(
        controller: controller,
        isTerminalAlive: { [weak self] id in self?.terminals[id] != nil },
        isSessionVisible: { [weak self] id in self?.isVisible(id) ?? false },
        onTerminalDidExit: { [weak self] id in self?.onTerminalExit(id) })

    /// Background tasks of every running Claude session in this window.
    lazy var backgroundTasks = BackgroundTaskMonitor(
        controller: controller,
        isAlive: { [weak self] id in
            guard let self else { return false }
            return self.chats[id] != nil || (self.terminals[id] != nil && !self.runtime.isExited(id))
        },
        isVisible: { [weak self] id in self?.isVisible(id) ?? false })

    init(controller: WorkspaceController) {
        self.controller = controller
        backgroundTasks.start()
        Self.all.add(self)
        // A note from a chat that started on a warm spare names the spare.
        controller.sessionForProcess = { [weak self] process in
            self?.chats.first { $0.value.session.processSessionID == process }?.key
        }
    }

    /// A terminal Claude stops at the folder-trust question until it's answered:
    /// the session needs you, until Claude records the answer or the terminal goes.
    /// `file`: where Claude keeps the answer (its own account's, if the workspace has one).
    func watchFolderTrust(_ id: UUID, workdir: String, record file: URL, terminal: TerminalSession) {
        guard ClaudeFolderTrust.isTrusted(workdir: workdir, record: file) == false else { return }
        Log.info(.workspace, "claude hasn't been told to trust \(workdir): the terminal will ask")
        controller.setWaiting(id, true, for: "you to trust this folder", ask: "Trust this folder? Answer in the terminal.")
        Task { [weak self, weak terminal] in
            // Read again (it can be megabytes of JSON) only once it's been written.
            let record = file.path(percentEncoded: false)
            func written() -> Date? { (try? FileManager.default.attributesOfItem(atPath: record))?[.modificationDate] as? Date }
            var seen = written()
            while let self, let terminal, self.terminals[id] === terminal {
                try? await Task.sleep(for: .seconds(1))
                let now = written()
                guard now != seen else { continue }
                seen = now
                if ClaudeFolderTrust.isTrusted(workdir: workdir, record: file) != false { break }
            }
            self?.controller.setWaiting(id, false)
        }
    }

    /// End a session's chat, wherever it's shown (or with no pane showing it).
    /// `detaching` (quitting, the window closing): leave its agent running if
    /// it's held, so a turn in progress finishes and the next launch takes it up.
    func closeChat(_ id: UUID, detaching: Bool = false) {
        guard let chat = chats.removeValue(forKey: id) else { return }
        // What's attached in the composer goes back in the next chat's, and a
        // message queued behind its turn is kept for it (a reconnect sends it)
        // instead of vanishing.
        drafts[id, default: ChatDraft()].composer.attachments += chat.prepareToClose()
        if drafts[id]?.message.isEmpty == true, drafts[id]?.composer.isEmpty == true { drafts[id] = nil }
        if let waiting = chat.session.takeQueued() {
            drafts[id, default: ChatDraft()].putFirst(text: waiting.text, attachments: waiting.attachments)
        }
        let wasWorking = chat.session.phase == .running
        let left = detaching && chat.session.isHeld
        if left {
            if chat.session.detach(), let sid = chat.session.sessionID {
                KeepAwake.shared.whileHeld(container: chat.session.containerName, conversation: sid)
            }
        } else {
            chat.session.close()
        }
        // It won't say it stopped (closed sessions don't report): say so here.
        if wasWorking { _ = controller.reportActivity(id, working: false, at: .now) }
        // Its processes may not carry this session's tag (a warm spare's):
        // the next launch for this session reaps them by theirs too — unless
        // they were left running for it to take up.
        if !left { leftoverProcesses[id] = chat.session.processMatch }
        chat.removeFromSuperview()
        controller.setLive(id, false)
        controller.setWaiting(id, false)   // its question went with it
        controller.setPlanProgress(id, nil)   // and its turn's plan
        NotificationManager.shared.withdrawNeedsInput(sessionID: id)
        controller.setStopped(id, nil)   // a stopped chat's reason doesn't follow it to Terminal
    }

    /// End a session's terminal or chat here, so it can start in another
    /// section: the tag its processes carry when it isn't the session's own.
    func end(_ id: UUID) -> String? {
        closeChat(id)
        dropTerminal(id)
        launchFailures[id] = nil
        declinedRestores.remove(id)
        return leftoverProcesses.removeValue(forKey: id)
    }

    /// Tear down a session's terminal. That it exited (or was stopped) goes
    /// with it: the next terminal starts anew.
    func dropTerminal(_ id: UUID) {
        runtime.resetExit(id)
        guard let terminal = terminals.removeValue(forKey: id) else { return }
        terminal.view.removeFromSuperview()
        terminal.cleanup()
        runtime.terminalRemoved(id)
        searchWindows[id]?.close()
        searchWindows[id] = nil
    }

    /// Relaunch a chat, resuming its conversation (to take a new model): the
    /// pane showing it does it now; one off screen is closed, and starts
    /// again, taking the change, when a pane next shows it.
    func reconnectChat(_ id: UUID) {
        guard !isTornDown else { return }
        if let pane = paneShowing(id) { return pane.reconnectChat(id) }
        guard let session = controller.session(id: id), session.isChat, !pending.contains(id),
              chats[id] != nil else { return }
        Log.info(.workspace, "closing chat “\(session.name)” (off screen) to relaunch it when it's shown")
        closeChat(id)
    }

    /// A Claude model picked for a chat — under its composer, in its page, or
    /// on a Remote Control device: the folder's from now on, and the chat
    /// relaunches on it (resuming the conversation), now or when its turn
    /// ends — whichever pane shows it then, if any.
    func claudeModelPicked(_ id: UUID, _ model: String?) {
        controller.setClaudeModel(model)
        guard let chat = chats[id]?.session,
              ClaudePriceBook.normalize(model ?? "") != ClaudePriceBook.normalize(chat.launchModel ?? "") else { return }
        if case .running = chat.phase {
            chat.afterTurn = { [weak self] in self?.reconnectChat(id) }
        } else {
            reconnectChat(id)
        }
    }

    /// A Claude effort picked for a chat: the folder's from now on; a chat changes it live.
    func claudeEffortPicked(_ id: UUID, _ level: String?) {
        controller.setClaudeEffort(level)
        chats[id]?.session.setEffort(level)
    }

    /// Every window's surfaces: a session runs in one window at a time.
    private static let all = NSHashTable<SessionSurfaces>.weakObjects()

    /// Every open window's surfaces (Remote Control lists their chats).
    static var live: [SessionSurfaces] { all.allObjects.filter { !$0.isTornDown } }

    /// This window has the session's terminal or chat up, or starting.
    func isRunning(_ id: UUID) -> Bool { terminals[id] != nil || chats[id] != nil || pending.contains(id) }

    /// Another window (on the same folder) has this session running or
    /// starting. Launching here too would reap that one's agent.
    func isRunningElsewhere(_ id: UUID) -> Bool {
        Self.all.allObjects.contains { other in other !== self && !other.isTornDown && other.isRunning(id) }
    }

    /// This window closed and let go of `ids`: panes in the other windows that
    /// showed them as open here start them now (after the close is done).
    func releasedToOthers(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            for other in Self.all.allObjects where other !== self && !other.isTornDown {
                for id in ids where other.isShown(id) { other.onLaunched(id) }
            }
        }
    }
}

/// One pane of the detail area: shows a single session (terminal or chat)
/// from the window's shared `SessionSurfaces`, with its status, restart and
/// kit banner. `PaneTreeController` arranges several of these in splits.
@MainActor
final class TerminalStackController: NSViewController {
    /// Over a chat while files or an image are dragged onto it.
    private let attachDropZone = DropZoneOverlay()
    #if DEBUG
    var debugAttachDropZoneShown: Bool { !attachDropZone.isHidden }
    #endif

    private static let terminalPasteboardTypes: [NSPasteboard.PasteboardType] = [
        .fileURL, .URL, .string, .tiff, .png
    ]

    private let controller: WorkspaceController
    let surfaces: SessionSurfaces
    private var runtime: TerminalRuntimeController { surfaces.runtime }
    private var terminals: [UUID: TerminalSession] {
        get { surfaces.terminals }
        set { surfaces.terminals = newValue }
    }
    /// Sessions shown as native chat (ACP) instead of a terminal.
    private var chats: [UUID: ChatSessionView] {
        get { surfaces.chats }
        set { surfaces.chats = newValue }
    }
    /// Drafts for chats still starting (Services, Shortcuts).
    private var drafts: [UUID: ChatDraft] {
        get { surfaces.drafts }
        set { surfaces.drafts = newValue }
    }
    private var pending: Set<UUID> {
        get { surfaces.pending }
        set { surfaces.pending = newValue }
    }
    private var cancellables: Set<AnyCancellable> = []

    /// The session this pane shows (the pane tree decides; nil = empty pane).
    private(set) var shownSession: UUID?
    /// Focused pane: the one the sidebar selection and toolbar act on.
    var isFocused = true
    /// More than one pane in the window: Close does something.
    var hasNeighbors = false {
        didSet {
            updateDesign()
            emptyCloseButton.isHidden = !hasNeighbors
            updateStripName()
        }
    }
    /// Close this pane (title-strip ✕, shown when split).
    var onClosePane: (() -> Void)?
    /// The window's sidebar and Files toggles (on the strips at its top corners).
    var onToggleSidebar: (() -> Void)?
    var onToggleFiles: (() -> Void)?

    /// At the window's top-left with the sidebar hidden (room for the traffic
    /// lights, and the sidebar's toggle); at its top-right (the Files toggle).
    func setWindowCorners(leading: Bool, besideRail: Bool, trailing: Bool, filesShown: Bool) {
        titleStrip.isWindowLeading = leading
        titleStrip.isBesideRail = besideRail
        titleStrip.isWindowTrailing = trailing
        titleStrip.filesShown = filesShown
    }

    /// The title strip's Hide Apps / Show Apps, for this session.
    var onToggleApps: ((UUID) -> Void)?
    /// A board in the transcript's artboard strip was clicked: show it, on that artboard.
    var onShowArtboard: ((URL, String?) -> Void)?
    /// Panes other than this chat and its canvases are open.
    var othersWouldStay = false { didSet { if othersWouldStay != oldValue { updateDesign() } } }
    /// Several chats are up and this isn't the one you're in.
    var stepsBack: Bool {
        get { titleStrip.stepsBack }
        set { titleStrip.stepsBack = newValue }
    }

    /// The window's colors: the card's edge, and an app in use's light.
    var desk: DeskColors? {
        didSet {
            guard desk != oldValue else { return }
            titleStrip.desk = desk
            applyEdge(animated: false)
        }
    }

    /// What its title bar calls it, in the layouts' menus.
    var cardName: String { titleStrip.name ?? (shownBrowser != nil ? "Browser" : "Canvas") }
    /// Where this app is on the desk, for its title bar's map (nil: no map).
    var deskPosition: CGRect? {
        get { titleStrip.deskPosition }
        set { titleStrip.deskPosition = newValue }
    }
    /// The layouts this card's title bar offers.
    var layoutItems: () -> [NSMenuItem] = { [] }

    /// The agent using this pane's app now: "Claude", drawing on the canvas or
    /// driving the browser. Nil: nobody (a chat's own card never lights).
    private(set) var user: String? {
        didSet {
            guard user != oldValue else { return }
            titleStrip.user = user
            applyEdge(animated: true)
        }
    }

    func updateUser() {
        guard let owner = boardOwner, let canvas = shownCanvas(in: controller) else { return user = nil }
        let used = if let browser = canvas.browser {
            controller.browsers[owner]?.first { $0.id == browser }?.isWorking == true
        } else {
            controller.drawingCanvases.contains { $0.matches(canvas) }
        }
        user = used ? controller.session(id: owner)?.agent.displayName ?? "An agent" : nil
    }

    private func applyEdge(animated: Bool) {
        guard isViewLoaded, let desk else { return }
        view.layer?.fade("borderColor", to: (user == nil ? desk.edge : desk.workEdge).cgColor, animated: animated)
    }

    /// What the card is: its mark on the strip, its ✕, and the chat's artboard strip.
    func updateDesign() {
        guard isViewLoaded else { return }
        var shown: PaneStripView.Shown?
        if let board = shownBoard {
            let id = boardOwner ?? controller.designSession(forBoard: board)
            shown = .canvas(tint: id.flatMap(controller.session(id:))?.designTint?.color)
        } else if shownBrowser != nil {
            shown = .browser
        } else if let id = shownSession, let session = controller.session(id: id) {
            shown = .session(session.agent, tint: session.badgeTint?.color, icon: session.icon)
            chats[id]?.setArtboardStrip(color: session.designTint?.color,
                                        board: session.boardHidden ? controller.boardFolder(of: session) : nil)
        }
        titleStrip.shown = shown
        // An app's ✕ hides it. A chat's takes its apps too, so it's there
        // only when another pane would be left.
        titleStrip.canClose = boardOwner != nil || hasNeighbors && (shownSession == nil || othersWouldStay)
    }
    /// The sidebar's "+ New Session" menu (an empty pane's New Session).
    var newSessionMenu: (() -> NSMenu?)?
    /// Split this pane (title-strip buttons): a new empty pane on that side.
    var onSplit: ((PaneTreeController.Edge) -> Void)?
    /// Show the window's Files sidebar (the branch crumb's menu), just the changes or all.
    var onShowFiles: ((_ changesOnly: Bool) -> Void)?
    /// Open a file (from a link in the chat) in the window's Files sidebar.
    var onOpenFileInFiles: ((URL, Int?) -> Void)?
    /// An empty pane's own way out: New Session / Close Pane, under its hint.
    private let emptyActions = NSStackView()
    private let emptyNewButton = NSButton(title: "New Session", target: nil, action: nil)
    private let emptyCloseButton = NSButton(title: "Close Pane", target: nil, action: nil)
    /// A session that couldn't start: Try Again, and the settings that broke it.
    private let failureActions = NSStackView()
    private let retryButton = NSButton(title: "Try Again", target: nil, action: nil)
    private let editSettingsButton = NSButton(title: "Edit Kits…", target: nil, action: nil)
    /// A launch failure over kits sbx can't use here (`LegacyKitsError`): turn them off and go again.
    private let turnOffKitsButton = NSButton(title: "Turn Off Kit", target: nil, action: nil)
    private var kitsToTurnOff: [String] = []
    /// A launch failure over sbx's own kit builder (`KitBuildQueue.isRefusedStorage`): make one under another name.
    private let newBuilderButton = NSButton(title: "Use a New Builder", target: nil, action: nil)
    private var editSettingsPane: FolderSettingsPane = .kits

    private let host = NSView()
    /// The active session's identity, published to the window's native toolbar
    /// (agent badge + title/subtitle). `nil` when no session is shown.
    struct Chrome { let agent: AgentKind?; let title: String; let subtitle: String }
    var onChromeChange: ((Chrome?) -> Void)?
    /// Live status for the toolbar: text ("Working  ◷ 39m 16s" / "Ready") and
    /// whether the agent is currently working (drives the green tint).
    var onStatusChange: ((String, Bool) -> Void)?
    private var activeSessionID: UUID? { didSet { if activeSessionID != oldValue { updateSessionControls() } } }
    // Framed terminal
    private let frameView = NSView()
    /// Sandbox › folder › branch › name, and the pane's controls.
    private let titleStrip = PaneStripView()
    private var backgroundPopover: NSPopover?
    private var remotePopover: NSPopover?
    // Kit startup banner (failed / warning / still installing), above the frame.
    private let kitBanner = KitStartupBannerView()
    private var frameTopNoBanner: NSLayoutConstraint?
    private var frameTopWithBanner: NSLayoutConstraint?
    /// Banner findings the user dismissed (by `Content.signature`), so
    /// a poll doesn't bring the same banner back but a rebuild's new findings do.
    private var dismissedKitBanners: Set<String> = []
    /// Whether the pane is showing a session (active or exited); the banner then
    /// reports that session's container. When false, `kitBannerFallbackAgent`
    /// (set in the no-selection state) reports the workspace's primary container
    /// instead, so a failing sandbox is visible before any session is opened.
    private var kitBannerContextActive = false
    private var kitBannerFallbackAgent: AgentKind?
    // Centered status (building / no selection)
    private let statusStack = NSStackView()
    private let statusLabel = NSTextField(labelWithString: "Select a session")
    private let spinner = NSProgressIndicator.spinner(.regular)
    private let restartButton = NSButton()
    /// sbx's output while a sandbox is made (and beside a build that failed).
    private let buildLogView = BuildLogView()
    /// Whose build `buildLogView` shows (nil: it's hidden).
    private var buildLogAgent: AgentKind?
    /// Local event monitor that intercepts Cmd+V (image paste) and Cmd+F (search).
    private var pasteEventMonitor: Any?
    /// One search window per session; opened by Cmd+F, closed when session ends.
    private var searchWindows: [UUID: TerminalSearchWindowController] {
        get { surfaces.searchWindows }
        set { surfaces.searchWindows = newValue }
    }

    private var theme: ThemeColors { controller.theme.colors }

    init(controller: WorkspaceController, surfaces: SessionSurfaces) {
        self.controller = controller
        self.surfaces = surfaces
        super.init(nibName: nil, bundle: nil)
    }

    // MARK: Pane

    /// Show `id` in this pane (nil = empty).
    func show(_ id: UUID?) {
        shownSession = id
        clearBoard()
        emptyCanvasIfPutAway()
        refresh()
    }

    // MARK: Canvas

    /// The Canvas board this pane shows instead of a session (its folder).
    private(set) var shownBoard: URL?
    /// The chat it's shown beside (nil: opened on its own).
    private(set) var boardOwner: UUID?
    /// The board's page it shows (nil: not known yet, or an empty board).
    private(set) var shownPage: String?
    /// The canvas went to another page itself; which one it was.
    var onCanvasPage: ((CanvasRef) -> Void)?

    /// The canvas this pane shows, as its chat keeps it.
    func shownCanvas(in controller: WorkspaceController) -> CanvasRef? {
        if let shownBrowser { return CanvasRef(browser: shownBrowser) }
        return shownBoard.map { CanvasRef(board: controller.relativeBoard($0), page: shownPage) }
    }

    private func clearBoard() {
        shownBoard = nil
        boardOwner = nil
        shownPage = nil
        shownBrowser = nil
        browserView?.removeFromSuperview()   // its page goes on, off screen
        browserView = nil
    }

    // MARK: Browser

    /// The chat's browser this pane shows (`boardOwner` is the chat).
    private(set) var shownBrowser: UUID?
    private var browserView: NSView?

    /// Show one of `owner`'s browsers in this pane (it replaces the session shown).
    func showBrowser(_ id: UUID, for owner: UUID) {
        clearBoard()
        shownBrowser = id
        boardOwner = owner
        shownSession = nil
        emptyCanvasIfPutAway()
        refresh()
    }

    private var browserTitle: String {
        guard let boardOwner, let shownBrowser else { return "Browser" }
        return controller.appName(CanvasRef(browser: shownBrowser), of: boardOwner) ?? "Browser"
    }

    private func showBrowserPage(_ id: UUID) {
        let view = browserView ?? {
            let made = NSHostingView(rootView: BrowserPane(hub: .hub(for: controller.rootURL), id: id))
            made.sizingOptions = []
            addTerminalView(made)
            browserView = made
            return made
        }()
        showBesideChat(view, folder: controller.rootURL, title: browserTitle, kind: "Browser")
    }
    private lazy var canvas: CanvasView = {
        let view = CanvasView()
        addTerminalView(view)
        // Its artboards came or went: the strip counts them, and names the board.
        view.onLoad = { [weak self, weak view] in
            guard let self, self.shownBoard != nil else { return }
            self.updateStripName()
            self.updateDesign()
            guard let page = view?.pageID, page != self.shownPage, let old = self.shownCanvas(in: self.controller) else { return }
            self.shownPage = page
            self.onCanvasPage?(old)
        }
        madeCanvas = view
        return view
    }()
    /// The canvas, once there is one (reading `canvas` would make it).
    private var madeCanvas: CanvasView?

    /// A board put away leaves nothing running: hidden, the canvas kept its
    /// folder watcher and a web view per artboard, reloading as the agent drew.
    private func emptyCanvasIfPutAway() {
        if shownBoard == nil { madeCanvas?.show(nil) }
    }

    /// Show a board's folder in this pane (it replaces the session shown), on
    /// `page`, beside the chat `owner`.
    func showBoard(_ folder: URL?, page: String? = nil, for owner: UUID? = nil) {
        clearBoard()
        shownBoard = folder
        boardOwner = folder == nil ? nil : owner
        shownPage = page
        if folder != nil { shownSession = nil }
        emptyCanvasIfPutAway()
        refresh()
    }

    private func showCanvas(_ folder: URL) {
        canvas.show(folder, page: shownPage, standalone: boardOwner == nil)
        showBesideChat(canvas, folder: folder, title: canvas.board?.title ?? folder.lastPathComponent,
                       kind: "Canvas · \(folder.path(percentEncoded: false).tildeAbbreviated)")
    }

    /// A canvas or a browser fills the pane: nothing of a session's shows.
    private func showBesideChat(_ view: NSView, folder: URL, title: String, kind: String) {
        hideHostContents(except: view)
        view.isHidden = false
        activeSessionID = nil
        frameView.isHidden = false
        restartButton.isHidden = true
        spinner.stopAnimation(nil)
        statusStack.isHidden = true
        emptyActions.isHidden = true
        failureActions.isHidden = true
        buildLogView.isHidden = true
        kitBannerContextActive = false
        titleStrip.update(folder: folder, access: controller.sandboxAccess(for: folder, agent: controller.primaryAgent))
        titleStrip.setViewMode(nil)
        updateStripName()
        onChromeChange?(Chrome(agent: nil, title: title, subtitle: kind))
        onStatusChange?("", false)
    }

    /// Bring one of the shown board's artboards into view.
    func revealArtboard(_ id: String) {
        guard shownBoard != nil else { return }
        canvas.reveal(id)
    }

    #if DEBUG
    var debugCanvas: CanvasView? { shownBoard == nil ? nil : canvas }
    #endif

    /// Whether this pane shows a live chat.
    var showsChat: Bool { shownSession.map { chats[$0] != nil } ?? false }

    /// Send a message to the chat this pane shows; false if it shows none.
    func sendToChat(_ text: String, attachments: [ChatAttachment]) -> Bool {
        guard let id = shownSession, let chat = chats[id] else { return false }
        chat.applyDraft(text: text, urls: [], attachments: attachments, send: true)
        return true
    }

    /// Re-send this pane's identity/status to the window (it became focused).
    func reemitChrome() {
        if let board = shownBoard { return showCanvas(board) }
        if let browser = shownBrowser { return showBrowserPage(browser) }
        if let id = activeSessionID, id == shownSession, let session = controller.session(id: id) {
            configureHeader(session)
            updateHeaderStatus(id)
        } else {
            onChromeChange?(nil)
            onStatusChange?("", false)
        }
    }

    /// The strip names what the pane shows: it's the title bar (there's no other).
    private func updateStripName() {
        // Where the session runs (a board, or nothing, runs nowhere).
        let shown = shownBoard == nil ? activeSessionID.flatMap(controller.session(id:)) : nil
        titleStrip.runner = shown.map { controller.place(of: $0).runner }
        titleStrip.moveItems = { [weak self] in
            guard let self, self.shownBoard == nil, let id = self.activeSessionID else { return [] }
            return (self.view.window?.windowController as? MainWindowController)?.moveItems(for: id) ?? []
        }
        if let board = shownBoard {
            // Beside its chat, by its page; on its own, by its board.
            guard let boardOwner else { return titleStrip.setName(canvas.board?.title ?? board.lastPathComponent) }
            let listed = madeCanvas?.showsAllPages == true ? nil
                : shownCanvas(in: controller).flatMap { controller.appName($0, of: boardOwner) }
            return titleStrip.setName(listed ?? madeCanvas?.stripLabel ?? "Canvas")
        }
        if shownBrowser != nil { return titleStrip.setName(browserTitle) }
        guard let id = activeSessionID, let session = controller.session(id: id) else {
            return titleStrip.setName(nil)
        }
        titleStrip.setName(controller.displayName(of: session))
    }

    /// Hide everything in this pane's host except `keep`.
    private func hideHostContents(except keep: NSView? = nil) {
        for v in host.subviews where v !== keep {
            v.isHidden = true
            (v as? AppTerminalView)?.setSurfaceVisible(false)
        }
    }

    /// Bring a session's view into this pane (it may have been in another).
    private func adopt(_ view: NSView) {
        guard view.superview !== host else { return }
        view.removeFromSuperview()
        addTerminalView(view)
        (view as? AppTerminalView)?.setSurfaceVisible(false)   // re-armed visible by the caller
    }

    /// The pane's views were re-attached to the window (split rebuild): a
    /// libghostty surface stops drawing until its visibility is re-asserted.
    func redrawSurface() {
        guard let id = shownSession, let terminal = terminals[id], terminal.view.superview === host,
              !terminal.view.isHidden else { return }
        terminal.view.setSurfaceVisible(false)
        terminal.view.setSurfaceVisible(true)
    }

    @objc private func closePaneClicked() { onClosePane?() }

    /// The sandbox wouldn't come up: say why, and offer to fix the settings or retry.
    /// Show `agent`'s build log under the status (hidden while it has none).
    private func showBuildLog(_ agent: AgentKind?) {
        buildLogAgent = agent
        updateBuildLog(controller.buildLogs)
    }

    private func updateBuildLog(_ logs: [AgentKind: BuildLog]) {
        guard let agent = buildLogAgent, let log = logs[agent], !log.isEmpty else {
            buildLogView.isHidden = true
            return
        }
        buildLogView.show(log)
        buildLogView.isHidden = false
    }

    private func showLaunchFailure(_ message: String) {
        let session = shownSession.flatMap { controller.session(id: $0) }
        let inSandbox = session.map { !controller.runsOnMac($0) } ?? true
        let title = "Couldn't start \(inSandbox ? "the sandbox" : "it on this Mac")"
        // Not once the other builder's in use: then it isn't the way out.
        let refusedBuilder = inSandbox && KitBuildQueue.isRefusedStorage(message) && !KitBuilderOverride.isOn
        // The same words are in sbx's output below: not said twice.
        let logged = inSandbox ? session.flatMap { controller.buildLogs[$0.containerAgentKind] }?.ends(with: message) == true : false
        showStatus(refusedBuilder ? title + "\n\n" + Self.refusedBuilderNote
                   : logged ? title : title + "\n\n" + message, busy: false)
        // Its sandbox's build failed: what sbx printed up to then.
        if inSandbox, let agent = session?.containerAgentKind,
           case .failed = controller.containerPhases[agent] {
            showBuildLog(agent)
        }
        let lower = message.lowercased()
        editSettingsPane = lower.contains("kit") ? .kits : .sandbox
        editSettingsButton.title = editSettingsPane == .kits ? "Edit Kits…"
            : lower.contains("mount") ? "Edit Mounts…" : "Sandbox Settings…"
        editSettingsButton.isHidden = !inSandbox
        // Kits in sbx's older format: one click turns them off and starts it again.
        kitsToTurnOff = (inSandbox ? session : nil)
            .map { controller.legacyKits(for: $0.containerAgentKind) } ?? []
        turnOffKitsButton.title = kitsToTurnOff.count == 1
            ? "Turn Off “\(KitStore.displayName(kitsToTurnOff[0]))”" : "Turn Off \(kitsToTurnOff.count) Kits"
        turnOffKitsButton.isHidden = kitsToTurnOff.isEmpty
        newBuilderButton.isHidden = !refusedBuilder
        newBuilderButton.isEnabled = true
        turnOffKitsButton.keyEquivalent = kitsToTurnOff.isEmpty ? "" : "\r"
        newBuilderButton.keyEquivalent = kitsToTurnOff.isEmpty && !newBuilderButton.isHidden ? "\r" : ""
        retryButton.keyEquivalent = kitsToTurnOff.isEmpty && newBuilderButton.isHidden ? "\r" : ""
        failureActions.isHidden = false
    }

    private static let refusedBuilderNote = "Your kits are fine. sbx 0.56 and 0.57 can’t build kits over the build cache "
        + "an older sbx left on this Mac; Docker has fixed it for sbx 0.58. Until then, a new builder with an empty "
        + "cache works. It adds Docker’s builder image (\(KitBuilderOverride.source)) to the kit sources sbx allows."

    @objc private func useNewBuilderForFailure() {
        guard let id = shownSession else { return }
        newBuilderButton.isEnabled = false
        Task { [weak self] in
            do {
                try await SbxClient.shared.useNewKitBuilder()
                guard let self else { return }
                surfaces.launchFailures[id] = nil
                surfaces.declinedRestores.remove(id)
                refresh()
            } catch {
                self?.newBuilderButton.isEnabled = true
                Alerts.inform("Couldn’t set up a new builder", error.localizedDescription, style: .warning, in: self?.view.window)
            }
        }
    }

    @objc private func turnOffKitsForFailure() {
        guard !kitsToTurnOff.isEmpty else { return }
        controller.turnOffKits(kitsToTurnOff)
        kitsToTurnOff = []
        retryLaunch()
    }

    @objc private func retryLaunch() {
        guard let id = shownSession else { return }
        surfaces.launchFailures[id] = nil
        surfaces.declinedRestores.remove(id)
        refresh()
    }

    @objc private func editSettingsForFailure() {
        NotificationCenter.default.post(name: InspectorView.openRequest, object: controller,
                                        userInfo: ["pane": editSettingsPane.rawValue])
    }
    /// The sidebar's "+ New Session" menu, under the button; what's picked opens
    /// here (this pane has focus from the click).
    @objc private func newSessionClicked() {
        newSessionMenu?()?.popUp(positioning: nil, at: NSPoint(x: 0, y: emptyNewButton.bounds.height + 4),
                                 in: emptyNewButton)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let container = AppearanceReactiveView()
        // The window's appearance is authoritative; nudge the global appearance
        // source when it settles/changes (fixes the launch race in `.system` mode)
        // and repaint. `AppAppearance` re-resolving flips every window's palette.
        container.onAppearanceChange = { [weak self] appearance in
            AppAppearance.shared.systemAppearanceSettled(appearance)
            self?.applyTheme()
        }
        container.onPasteboardDrag = { [weak self] pasteboard in
            guard let self else { return false }
            let ok = canInsertPasteboard(pasteboard)
            // A chat says what a drop does: attach (a terminal types the path).
            let showZone = ok && activeSessionID.map { chats[$0] != nil } == true
            if attachDropZone.isHidden == showZone { attachDropZone.isHidden = !showZone }
            return ok
        }
        container.onPasteboardDrop = { [weak self] pasteboard in
            self?.attachDropZone.isHidden = true
            return self?.insertPasteboard(pasteboard) == true
        }
        container.onPasteboardDragEnd = { [weak self] in self?.attachDropZone.isHidden = true }
        container.registerForDraggedTypes(Self.terminalPasteboardTypes)
        container.wantsLayer = true   // so the panel background actually paints
        for v in [frameView, titleStrip, host] {
            v.translatesAutoresizingMaskIntoConstraints = false
            v.wantsLayer = true
        }

        // The pane is a card on the desk: its title bar over its content.
        container.layer?.cornerRadius = DeskView.cardRadius
        container.layer?.cornerCurve = .circular   // as its shadow's path is
        container.layer?.masksToBounds = true
        container.layer?.borderWidth = 1
        frameView.layer?.borderWidth = 0
        titleStrip.onShowFiles = { [weak self] changesOnly in self?.onShowFiles?(changesOnly) }
        titleStrip.onPickView = { [weak self] mode in self?.pickView(mode) }
        titleStrip.onSplitRight = { [weak self] in self?.onSplit?(.trailing) }
        titleStrip.onSplitDown = { [weak self] in self?.onSplit?(.bottom) }
        titleStrip.onClose = { [weak self] in self?.onClosePane?() }
        titleStrip.layoutItems = { [weak self] in self?.layoutItems() ?? [] }
        titleStrip.onToggleSidebar = { [weak self] in self?.onToggleSidebar?() }
        titleStrip.onToggleFiles = { [weak self] in self?.onToggleFiles?() }
        titleStrip.appsTitle = { [weak self] in self?.activeSessionID.flatMap { self?.controller.appsTitle(of: $0) } }
        titleStrip.onToggleApps = { [weak self] in
            if let id = self?.activeSessionID { self?.onToggleApps?(id) }
        }
        titleStrip.onBoardWindow = { [weak self] in
            if let board = self?.shownBoard { BoardWindowController.show(board, page: self?.shownPage) }
        }
        titleStrip.onStopSession = { [weak self] in self?.stopClicked() }
        titleStrip.onRestartSession = { [weak self] in self?.headerRestartClicked() }
        titleStrip.onRemote = { [weak self] anchor in self?.showRemoteControl(below: anchor) }
        frameView.addSubview(titleStrip)
        frameView.addSubview(host)
        attachDropZone.setTitle("Drop to attach", symbol: "paperclip")
        attachDropZone.isHidden = true
        attachDropZone.translatesAutoresizingMaskIntoConstraints = false
        attachDropZone.setAccessibilityIdentifier("chat-attach-drop-zone")
        frameView.addSubview(attachDropZone)
        NSLayoutConstraint.activate([
            attachDropZone.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 8),
            attachDropZone.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -8),
            attachDropZone.topAnchor.constraint(equalTo: host.topAnchor, constant: 8),
            attachDropZone.bottomAnchor.constraint(equalTo: host.bottomAnchor, constant: -8),
        ])

        // Centered status.
        statusLabel.alignment = .center
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.font = .role(.body)
        // Selectable so errors (e.g. sbx create failures) can be copied out;
        // long ones wrap within the pane instead of running off both sides.
        statusLabel.isSelectable = true
        statusLabel.maximumNumberOfLines = 0
        statusLabel.lineBreakMode = .byWordWrapping
        statusLabel.cell?.wraps = true
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusStack.orientation = .vertical
        statusStack.alignment = .centerX
        statusStack.spacing = 12
        statusStack.translatesAutoresizingMaskIntoConstraints = false
        restartButton.title = "Restart Session"
        restartButton.bezelStyle = .rounded
        restartButton.controlSize = .large
        restartButton.target = self
        restartButton.action = #selector(restartClicked)
        restartButton.isHidden = true
        statusStack.addArrangedSubview(spinner)
        statusStack.addArrangedSubview(statusLabel)
        buildLogView.isHidden = true
        statusStack.addArrangedSubview(buildLogView)
        statusStack.addArrangedSubview(restartButton)
        // An empty pane (just split, or its session closed): say how to fill
        // it, and offer New Session / Close right there.
        emptyNewButton.bezelStyle = .rounded
        emptyNewButton.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)
        emptyNewButton.imagePosition = .imageLeading
        emptyNewButton.target = self
        emptyNewButton.action = #selector(newSessionClicked)
        emptyNewButton.setAccessibilityIdentifier("empty-pane-new")
        emptyCloseButton.bezelStyle = .rounded
        emptyCloseButton.target = self
        emptyCloseButton.action = #selector(closePaneClicked)
        emptyCloseButton.isHidden = true
        emptyCloseButton.setAccessibilityIdentifier("empty-pane-close")
        emptyActions.orientation = .horizontal
        emptyActions.spacing = 10
        emptyActions.setViews([emptyNewButton, emptyCloseButton], in: .leading)
        emptyActions.isHidden = true
        statusStack.addArrangedSubview(emptyActions)
        for b in [retryButton, editSettingsButton, turnOffKitsButton, newBuilderButton] { b.bezelStyle = .rounded; b.target = self }
        turnOffKitsButton.action = #selector(turnOffKitsForFailure)
        turnOffKitsButton.setAccessibilityIdentifier("turnOffKits")
        newBuilderButton.action = #selector(useNewBuilderForFailure)
        newBuilderButton.setAccessibilityIdentifier("newKitBuilder")
        newBuilderButton.isHidden = true
        retryButton.action = #selector(retryLaunch)
        retryButton.keyEquivalent = "\r"
        editSettingsButton.action = #selector(editSettingsForFailure)
        failureActions.orientation = .horizontal
        failureActions.spacing = 10
        failureActions.setViews([editSettingsButton, turnOffKitsButton, retryButton, newBuilderButton], in: .leading)
        failureActions.isHidden = true
        statusStack.addArrangedSubview(failureActions)

        // The session identity + actions now live in the window's native
        // NSToolbar (see MainWindowController); the detail pane is just the framed
        // terminal, anchored below the toolbar via the safe-area guide.
        container.addSubview(frameView)
        container.addSubview(statusStack)

        // Kit startup banner: sits between the toolbar and the framed terminal
        // when a kit failed/warned/is still installing; otherwise collapsed.
        kitBanner.translatesAutoresizingMaskIntoConstraints = false
        kitBanner.isHidden = true
        kitBanner.onShowLog = { [weak self] agent in self?.controller.openKitLog(for: agent) }
        kitBanner.onRebuild = { [weak self] agent in self?.confirmKitRebuild(for: agent) }
        kitBanner.onDismiss = { [weak self] signature in
            self?.dismissedKitBanners.insert(signature)
            self?.updateKitBanner()
        }
        kitBanner.onAdopt = { [weak self] agent in self?.controller.adoptKitDrift(for: agent) }
        kitBanner.onIgnoreDrift = { [weak self] agent in self?.controller.ignoreKitDrift(for: agent) }
        container.addSubview(kitBanner)
        // The kit banner goes under the strip, over the content.
        let frameTopNoBanner = host.topAnchor.constraint(equalTo: titleStrip.bottomAnchor)
        let frameTopWithBanner = host.topAnchor.constraint(equalTo: kitBanner.bottomAnchor, constant: 12)
        self.frameTopNoBanner = frameTopNoBanner
        self.frameTopWithBanner = frameTopWithBanner

        NSLayoutConstraint.activate([
            kitBanner.topAnchor.constraint(equalTo: titleStrip.bottomAnchor, constant: 12),
            kitBanner.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            kitBanner.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
            frameTopNoBanner,
            frameView.topAnchor.constraint(equalTo: container.topAnchor),
            frameView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            frameView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            frameView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            titleStrip.topAnchor.constraint(equalTo: frameView.topAnchor),
            titleStrip.leadingAnchor.constraint(equalTo: frameView.leadingAnchor),
            titleStrip.trailingAnchor.constraint(equalTo: frameView.trailingAnchor),
            titleStrip.heightAnchor.constraint(equalToConstant: PaneStripView.height),
            host.leadingAnchor.constraint(equalTo: frameView.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: frameView.trailingAnchor),
            host.bottomAnchor.constraint(equalTo: frameView.bottomAnchor),

            statusStack.centerXAnchor.constraint(equalTo: frameView.centerXAnchor),
            statusStack.widthAnchor.constraint(lessThanOrEqualTo: frameView.widthAnchor, constant: -48),
            statusLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 560),
            statusStack.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            // As big as the pane allows, up to 880×440 (the stack keeps it inside):
            // the steps beside sbx's log.
            buildLogView.heightAnchor.constraint(lessThanOrEqualTo: frameView.heightAnchor, multiplier: 0.62),
        ])
        // Below windowSizeStayPut: the log fills what the pane has, never
        // holds the window (or a split) open.
        for size in [buildLogView.widthAnchor.constraint(equalToConstant: 880),
                     buildLogView.heightAnchor.constraint(equalToConstant: 440)] {
            size.priority = NSLayoutConstraint.Priority(NSLayoutConstraint.Priority.windowSizeStayPut.rawValue - 10)
            size.isActive = true
        }
        // A tall message takes its room from the log, not from the buttons under it.
        for edge in [statusStack.topAnchor.constraint(greaterThanOrEqualTo: titleStrip.bottomAnchor, constant: 12),
                     statusStack.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor, constant: -20)] {
            edge.priority = NSLayoutConstraint.Priority(NSLayoutConstraint.Priority.windowSizeStayPut.rawValue - 5)
            edge.isActive = true
        }
        self.view = container
        applyTheme()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        NotificationCenter.default.addObserver(self, selector: #selector(systemDidWake),
                                               name: SystemSleep.didWake, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(remoteControlEnabledChanged),
                                               name: RemoteHub.enabledChanged, object: nil)
        // Intercept Cmd+V (image paste) and Cmd+F (search) before AppTerminalView
        // processes them. Both actions need a focused terminal view to activate.
        // Must not use `?? event` here: returning nil is how we consume the event;
        // falling back to `event` when nil is returned would pass it through to the
        // terminal, causing ghostty to type a stray "v" after injecting the path.
        pasteEventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handleTerminalKeyEquivalent(event)
        }
        controller.$revision.dropFirst().sink { [weak self] _ in
            self?.pruneClosed(); self?.refresh()
        }.store(in: &cancellables)
        controller.$activity.sink { [weak self] activity in
            // A rebuild recreates a container, so the exec processes of the
            // sessions in it are dead — drop those so re-selecting relaunches.
            if activity?.hasPrefix("Rebuilding") == true { self?.dropRebuildingSessions() }
            self?.refresh()
        }.store(in: &cancellables)
        controller.theme.$colors.dropFirst().sink { [weak self] c in self?.applyTheme(c) }
            .store(in: &cancellables)
        controller.$rootProfile.dropFirst().sink { [weak self] profile in
            guard let self else { return }
            for chat in self.chats.values { chat.applySendColor(sidebarHex: profile.sidebarHex, dark: self.theme.isDark) }
        }.store(in: &cancellables)
        // Its page went somewhere, or is called something new.
        controller.$browsers.dropFirst().sink { [weak self] _ in
            guard let self, self.shownBrowser != nil else { return }
            self.updateStripName()
            self.updateDesign()
        }.store(in: &cancellables)
        // Kit startup findings arrive asynchronously after the container is up.
        // (`@Committed` publishes after the store, so reading the controller here
        // sees the new findings.)
        controller.$kitStartup.dropFirst().sink { [weak self] _ in self?.updateKitBanner() }
            .store(in: &cancellables)
        // The sandbox answered what it is: its crumb's tooltip says so.
        controller.$sandboxSystems.dropFirst().sink { [weak self] _ in
            guard let self else { return }
            if let id = self.activeSessionID, let session = self.controller.session(id: id) {
                self.configureHeader(session)
            }
        }.store(in: &cancellables)
        // A tapped "background task finished" notification opens the list.
        NotificationCenter.default.publisher(for: NotificationManager.showBackgroundTasks)
            .sink { [weak self] note in
                guard let self, let id = note.object as? UUID, id == self.activeSessionID else { return }
                Task {
                    try? await Task.sleep(for: .milliseconds(300))
                    self.showBackgroundTasks()
                }
            }
            .store(in: &cancellables)
        controller.$buildLogs.dropFirst().sink { [weak self] logs in self?.updateBuildLog(logs) }
            .store(in: &cancellables)
        controller.$kitDrift.dropFirst().sink { [weak self] _ in self?.updateKitBanner() }
            .store(in: &cancellables)
        // Live-update the toolbar status when runtime state changes (status, name, etc.).
        controller.$runtimes.dropFirst().sink { [weak self] _ in
            guard let self, let id = self.activeSessionID else { return }
            self.updateHeaderStatus(id)
        }.store(in: &cancellables)
        // Tick the work timer every second via the shared workspace clock.
        controller.clockTick.dropFirst()
            .sink { [weak self] _ in
                guard let self, let id = self.activeSessionID,
                      self.controller.runtime(id)?.status == .working else { return }
                self.updateHeaderStatus(id)
            }
            .store(in: &cancellables)
    }

    private func applyTheme(_ c: ThemeColors? = nil) {
        let c = c ?? controller.theme.colors
        view.layer?.backgroundColor = c.panel.cgColor
        frameView.layer?.backgroundColor = c.termBg.cgColor
        frameView.layer?.borderColor = c.border.cgColor
        host.layer?.backgroundColor = c.termBg.cgColor
        kitBanner.applyTheme(c)
        buildLogView.applyTheme(c)
        titleStrip.applyTheme(c)
        for chat in chats.values { chat.applySendColor(sidebarHex: controller.rootProfile.sidebarHex, dark: c.isDark) }
    }

    // MARK: Display

    /// Single source of truth for what the detail pane shows.
    func refresh() {
        defer { updateDesign() }
        titleStrip.showsBoardWindowButton = shownBoard != nil
        if let board = shownBoard { return showCanvas(board) }
        if let browser = shownBrowser { return showBrowserPage(browser) }
        // Another sandbox building doesn't hide a session that's already up —
        // its own being rebuilt does (what's on screen is about to go). One on
        // this Mac has nothing to do with any.
        let onMac = shownSession.flatMap { controller.session(id: $0) }.map(controller.runsOnMac) ?? false
        let live = shownSession.map { terminals[$0] != nil || chats[$0] != nil } ?? false
        let ownRebuilding = shownSession.flatMap { controller.session(id: $0) }
            .map { controller.containerPhases[$0.containerAgentKind] == .rebuilding } ?? false
        if controller.isBuilding, !onMac, !live || ownRebuilding {
            showStatus(controller.activity ?? "Building…", busy: true)
            // The shown session's sandbox when it's the one building, else the one that is.
            let own = shownSession.flatMap { controller.session(id: $0) }?.containerAgentKind
            showBuildLog(own.flatMap { controller.containerPhases[$0]?.isBuilding == true ? $0 : nil }
                         ?? controller.containerPhases.first { $0.value.isBuilding }?.key)
            return
        }
        guard let id = shownSession, let session = controller.session(id: id) else {
            onChromeChange?(nil)   // no session → window title falls back to folder
            onStatusChange?("", false)
            showStatus("Pick a session in the sidebar, or drag one here", busy: false)
            emptyActions.isHidden = false
            // No session: still surface the primary container's kit problems.
            kitBannerFallbackAgent = controller.uses(.sandbox) ? controller.primaryAgent : nil
            updateKitBanner()
            return
        }
        if session.isChat, let failure = surfaces.launchFailures[id], chats[id] == nil {
            return showLaunchFailure(failure)
        }
        if session.isChat {
            dropTerminal(id)   // switched terminal → chat (a stopped one's exit goes too)
            if let chat = chats[id], chat.session.needsReconnect, !SystemSleep.isAsleep, autoReconnect(id) {
                return   // its agent died off screen (e.g. while the Mac slept): bring it back
            }
            if let chat = chats[id] { showChat(id, chat) } else { launchChat(session) }
            return
        }
        if let failure = surfaces.launchFailures[id], terminals[id] == nil, chats[id] == nil {
            return showLaunchFailure(failure)
        }
        if chats[id] != nil { closeChat(id) }   // switched chat → terminal
        if runtime.isExited(id) {
            showExited(session)
        } else if terminals[id] != nil {
            showActive(id)
        } else {
            launch(session)
        }
    }

    private func showStatus(_ text: String, busy: Bool) {
        // Nothing live here now: toolbar Stop/Restart mustn't reach a session
        // this pane no longer shows.
        activeSessionID = nil
        hideHostContents()
        frameView.isHidden = true
        restartButton.isHidden = true
        emptyActions.isHidden = true
        failureActions.isHidden = true
        buildLogAgent = nil
        buildLogView.isHidden = true
        statusLabel.stringValue = text
        if busy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        statusStack.isHidden = false
        kitBannerContextActive = false
        kitBannerFallbackAgent = nil
        updateKitBanner()
    }

    // MARK: Kit startup banner

    /// Rebuild from the kit banner: confirm (it ends the container's sessions),
    /// then force-recreate so the current kit contents are applied.
    private func confirmKitRebuild(for agent: AgentKind) {
        let name = controller.containerName(for: agent)
        guard Alerts.confirm("Rebuild “\(name)”?",
                             "The sandbox is recreated with the current kits and mounts, which reloads every "
                             + "kit’s contents. Any session running in it will end. Workspace files are kept.",
                             confirm: "Rebuild", destructive: true) else { return }
        controller.rebuildContainer(for: agent, force: true)
    }

    /// Show/hide the kit startup banner for the active session's container.
    /// Findings come from `WorkspaceController.kitStartup` (polled from the
    /// sandbox's dispatcher log); a dismissed finding stays hidden until the
    /// findings change (e.g. after a rebuild).
    private func updateKitBanner() {
        var content: KitStartupBannerView.Content?
        var agent: AgentKind?
        if kitBannerContextActive, let id = activeSessionID, let session = controller.session(id: id) {
            // (On this Mac there's no sandbox for its kits to be in.)
            agent = controller.runsOnMac(session) ? nil : session.containerAgentKind
        } else if let fallback = kitBannerFallbackAgent {
            agent = fallback
        }
        if let agent, let status = controller.kitStartupStatus(for: agent), status.fetchError == nil {
            let candidate = KitStartupBannerView.Content(agent: agent, status: status)
            if candidate.isVisible, !dismissedKitBanners.contains(candidate.signature) { content = candidate }
        }
        // Startup problems take the slot first; kit drift shows when there are none.
        if content == nil, let agent, let drift = controller.kitDrift[agent] {
            let candidate = KitStartupBannerView.Content(agent: agent, drift: drift)
            if candidate.isVisible, !dismissedKitBanners.contains(candidate.signature) { content = candidate }
        }
        let show = content != nil
        if let content { kitBanner.configure(content) }
        kitBanner.isHidden = !show
        frameTopNoBanner?.isActive = !show
        frameTopWithBanner?.isActive = show
    }

    /// Runtime controller reported a deduped terminal/process exit.
    func terminalRuntimeDidExit(_ id: UUID) {
        if shownSession == id, let session = controller.session(id: id) {
            showExited(session)
        }
    }

    /// In-pane "process ended → restart" prompt (keeps the rest of the app usable,
    /// unlike a window-blocking modal that could fire for a background session).
    private func showExited(_ session: Session) {
        activeSessionID = session.id
        hideHostContents()
        configureHeader(session)
        updateHeaderStatus(session.id)
        frameView.isHidden = true
        spinner.stopAnimation(nil)
        statusLabel.stringValue = "\(session.agent.displayName) exited."
        restartButton.isHidden = false
        // Whatever the stack last offered (an empty pane's, a failed launch's) isn't for this.
        emptyActions.isHidden = true
        failureActions.isHidden = true
        statusStack.isHidden = false
        kitBannerContextActive = true
        updateKitBanner()
    }

    @objc private func restartClicked() {
        guard let id = activeSessionID, let session = controller.session(id: id) else { return }
        if session.isChat {
            closeChat(id)
            launchChat(session)
            return
        }
        runtime.resetExit(id)
        // Drop the dead terminal so launch() builds a fresh one.
        if let terminal = terminals[id] {
            terminal.view.removeFromSuperview()
            terminal.cleanup()
            terminals[id] = nil
            runtime.terminalRemoved(id)
        }
        restartButton.isHidden = true
        launch(session)
    }

    // MARK: Header session actions

    /// Open the active session's working directory in Finder (its own window,
    /// showing the project's contents — not the parent with the folder selected).
    @objc func revealInFinderClicked() {
        guard let id = activeSessionID, let s = controller.session(id: id) else { return }
        NSWorkspace.shared.open(URL(filePath: s.workdir, directoryHint: .isDirectory))
    }

    /// Stop the active session's agent (terminate the terminal) → restart prompt.
    @objc func stopClicked() {
        if let id = activeSessionID, let chat = chats[id] {
            chat.session.cancel()   // stop the running turn; the chat stays open
            return
        }
        guard let id = activeSessionID, terminals[id] != nil else { return }
        terminals[id]?.view.removeFromSuperview()
        terminals[id]?.cleanup()
        terminals[id] = nil
        runtime.terminalRemoved(id)
        runtime.terminalDidExit(id)
        updateSessionControls()
    }

    /// Restart the active session from the header/toolbar.
    @objc func headerRestartClicked() { restartClicked() }

    /// Toolbar: show the active session as a native chat, or back as a
    /// terminal, for agents that can chat (`SbxCommand.supportsACP`). Same
    /// conversation either way (resumed in the new surface).
    @objc func toggleChatClicked() {
        guard let id = activeSessionID, let session = controller.session(id: id),
              SbxCommand.supportsACP(session.agent) else { return }
        controller.setChat(id, !session.isChat)
    }

    /// The strip's Chat | Terminal: show the session that way (same conversation).
    private func pickView(_ mode: PaneViewMode) {
        guard let id = activeSessionID, let session = controller.session(id: id),
              PaneViewMode.current(for: session) != nil, session.isChat != (mode == .chat) else { return }
        controller.setChat(id, mode == .chat)
    }

    /// Show the terminal for `id` in this pane (moving it here if it was in
    /// another), hiding the rest and the status.
    private func showActive(_ id: UUID) {
        guard let terminal = terminals[id], let session = controller.session(id: id) else { return }
        adopt(terminal.view)
        hideHostContents(except: terminal.view)
        terminal.view.isHidden = false
        terminal.view.setSurfaceVisible(true)
        activeSessionID = id
        configureHeader(session)
        updateHeaderStatus(id)
        frameView.isHidden = false
        spinner.stopAnimation(nil)
        statusStack.isHidden = true
        kitBannerContextActive = true
        updateKitBanner()
        if isFocused { view.window?.makeFirstResponder(terminals[id]?.view) }
    }

    private func configureHeader(_ session: Session) {
        let container = controller.runsOnMac(session) ? AgentRunner.mac.placeTitle : controller.containerName(for: session.containerAgentKind)
        // The strip shows where the session runs: sandbox › folder › branch (› name).
        let folder = URL(filePath: session.workdir, directoryHint: .checkFileSystem)
        let access = controller.sandboxAccess(for: folder, agent: session.containerAgentKind)
        titleStrip.update(folder: folder, access: access)
        chats[session.id]?.setSandboxAccess(folder: folder, access: access)
        titleStrip.setViewMode(PaneViewMode.current(for: session))
        updateStripName()
        onChromeChange?(Chrome(agent: session.agent, title: controller.displayName(of: session),
                               subtitle: "\(container) · \(session.workdir.tildeAbbreviated)"))
    }

    /// The session's background tasks, under the strip (a tapped "finished"
    /// notification, the Session Details card).
    @objc func showBackgroundTasks() {
        guard let id = activeSessionID, view.window != nil else { return }
        let list = BackgroundTasksView(controller: controller, sessionIDs: { [id] },
                                       loadOutput: { [controller] sid, task in await controller.backgroundOutput(sid, task) },
                                       stopTask: { [weak self] sid, task in await self?.chats[sid]?.session.stopBackgroundTask(task.id) ?? false },
                                       canStop: { [weak self] sid, _ in self?.chats[sid] != nil })
        NSPopover.toggle(&backgroundPopover, below: titleStrip) {
            .hosting(list.frame(width: 420, height: 380))
        }
    }

    /// The composer's model chooser: persist for the workspace; a chat
    /// relaunches on it (Claude Code fixes its model at launch — we never type
    /// `/model` into the PTY); a terminal session offers a restart.
    func modelPicked(_ modelID: String?) {
        // A chat takes its model at launch too: it relaunches on it (`claudeModelPicked`).
        if let id = activeSessionID, let chat = chats[id]?.session {
            chat.pickClaudeModel(modelID)
            return
        }
        controller.setClaudeModel(modelID)
        offerClaudeRestart(changed: modelID != liveClaudeStatus?.model?.id,
                           title: "Restart with \(ClaudeModelChoice.title(forID: modelID))?",
                           what: "model")
    }

    /// Effort chooser: same deal as the model — fixed at launch via `--effort`.
    func effortPicked(_ level: String?) {
        // A chat changes effort live (`claudeEffortPicked`).
        if let id = activeSessionID, let chat = chats[id]?.session {
            chat.pickClaudeEffort(level)
            return
        }
        controller.setClaudeEffort(level)
        offerClaudeRestart(changed: level != liveClaudeStatus?.effort?.level,
                           title: "Restart with \(ClaudeEffortChoice.title(forID: level)) effort?",
                           what: "effort level")
    }

    private var liveClaudeStatus: ClaudeSessionStatus? {
        activeSessionID.flatMap { controller.claudeStatus($0) }
    }

    /// After a model/effort change, offer to restart the live Claude session so
    /// it relaunches (resuming the conversation) with the new flags.
    private func offerClaudeRestart(changed: Bool, title: String, what: String) {
        guard changed, let id = activeSessionID, let session = controller.session(id: id),
              session.agent == .claude, terminals[id] != nil, !runtime.isExited(id) else { return }
        guard Alerts.confirm(title, "Claude Code chooses its \(what) at launch. Restarting resumes this "
                             + "conversation with the new \(what). New sessions in this workspace use it either way.",
                             confirm: "Restart", cancel: "Not Now", style: .informational) else { return }
        restartClicked()
    }

    /// The strip's session controls: Stop while a terminal runs (a chat's turn
    /// stops in its composer), Restart for any session; none in an empty pane.
    private func updateSessionControls() {
        guard let id = activeSessionID, let session = controller.session(id: id) else {
            titleStrip.setRemote(nil)
            return titleStrip.setSessionControls(stop: nil, restart: nil)
        }
        titleStrip.setSessionControls(stop: chats[id] != nil ? nil : terminals[id] != nil, restart: true)
        titleStrip.setRemote(session.isChat && RemoteHub.shared.isEnabled ? session.isRemote : nil)
    }

    /// Remote Control was turned on or off for the app: the antenna shows or goes.
    @objc private func remoteControlEnabledChanged() {
        if !RemoteHub.shared.isEnabled { remotePopover?.close() }
        updateSessionControls()
    }

    /// The strip's Remote Control button: a popover with the chat's switch and,
    /// while it's on, its address.
    private func showRemoteControl(below anchor: NSView) {
        guard let id = activeSessionID, let session = controller.session(id: id), session.isChat else { return }
        let view = RemoteControlPopover(hub: .shared, sessionID: id, isOn: session.isRemote) { [weak self] on in
            guard let self else { return }
            self.controller.setRemote(id, on)
            self.updateSessionControls()
            Log.info(.app, "remote: Remote Control \(on ? "on" : "off") for “\(self.controller.displayName(id) ?? "?")”")
        }
        NSPopover.toggle(&remotePopover, below: anchor) { RemoteControlPopover.controller(view) }
    }

    private func updateHeaderStatus(_ id: UUID) {
        updateSessionControls()
        guard let rt = controller.runtime(id) else {
            onStatusChange?("", false)
            return
        }
        let label = rt.stoppedReason != nil ? "Stopped" : rt.status == .working ? "Working" : "Ready"
        let live = rt.liveWorkSeconds()
        let time = live > 0 ? "  ◷ \(formatWorkTime(live))" : ""
        onStatusChange?(label + time, rt.status == .working)
    }


    // MARK: Launch

    /// It moved here from the sandbox, and what it left running there is still
    /// ending: it starts once that's done.
    private func waitsToLeave(_ session: Session) -> Bool {
        let id = session.id
        guard let leaving = controller.leaving[id] else { return false }
        showStatus("Leaving the sandbox…", busy: true)
        guard pending.insert(id).inserted else { return true }
        Task { [surfaces] in
            await leaving.value
            surfaces.pending.remove(id)
            if !surfaces.isTornDown { surfaces.onLaunched(id) }
        }
        return true
    }

    /// Bring the session's container up (async), then create + show its terminal.
    private func launch(_ session: Session) {
        let id = session.id
        if waitsToLeave(session) { return }
        // Already starting (from another pane): say so here; it shows in
        // every pane showing it once it's up (`surfaces.onLaunched`).
        if pending.contains(id) { return showStatus("Starting \(session.agent.displayName)…", busy: true) }
        guard terminals[id] == nil else { return }
        if surfaces.isRunningElsewhere(id) { return showOpenElsewhere(session) }

        // Restore prior history: if this session ran before, resume that
        // conversation when its transcript still exists; if it's gone, ask
        // whether to start a new session instead.
        var resumeID: String? = nil
        // Pending from here: the question below runs a modal loop, and a
        // refresh during it (clearing the transcript id publishes) mustn't
        // start a second launch.
        pending.insert(id)
        // Its folder moved while it last ran: its conversation comes along now.
        controller.settleConversation(id)
        if let tid = session.transcriptID {
            if TranscriptReader.transcriptExists(agent: session.agent, workdir: session.workdir,
                                                 home: controller.launchHome(for: session), id: tid) {
                resumeID = tid
            } else if !surfaces.declinedRestores.contains(id), confirmStartFresh(session) {
                controller.clearTranscriptID(id)
            } else {
                // Declined: say so here (not ask on every refresh); Try Again asks again.
                pending.remove(id)
                surfaces.declinedRestores.insert(id)
                showStatus("“\(controller.displayName(of: session))”’s \(session.agent.displayName) history is no longer available.", busy: false)
                editSettingsButton.isHidden = true
                turnOffKitsButton.isHidden = true
                newBuilderButton.isHidden = true
                retryButton.keyEquivalent = "\r"
                failureActions.isHidden = false
                return
            }
        }

        showStatus(resumeID == nil ? "Starting \(session.agent.displayName)…"
                                   : "Restoring \(session.agent.displayName)…", busy: true)
        // Its `sbx exec` goes first: the window's background reads wait for it.
        SbxClient.launchBegan(id)

        // Holds the pane until the terminal is up (its exit handler holds it weakly).
        Task { [self] in
            // The Mac runner: the agent in your login shell here, no sandbox to bring up.
            let place = controller.place(of: session), account = controller.claudeAccount(of: place)
            let onMac = place.isMac
            if onMac, !session.agent.isBuiltin {
                pending.remove(id)
                SbxClient.launchSettled(id)
                surfaces.launchFailures[id] = "\(session.agent.displayName) is a custom agent from a kit, so it only runs in "
                    + "a sandbox, and this chat runs on this Mac. Start it in a sandbox."
                surfaces.onLaunched(id)
                return
            }
            let containerName = onMac ? MacAgent.placeName : await controller.ensureContainerReady(for: session.containerAgentKind)
            // The hold is for the launch itself, however long the sandbox took;
            // once the terminal's there, finding its exec ends it.
            SbxClient.launchBegan(id)
            defer {
                pending.remove(id)
                if terminals[id] == nil { SbxClient.launchSettled(id) }
            }
            guard !surfaces.isTornDown else { return }
            guard let containerName else {
                let message = controller.lastError ?? "Failed to start the sandbox."
                surfaces.launchFailures[id] = message
                surfaces.onLaunched(id)
                return
            }
            // The session may have been closed while the container came up.
            guard controller.session(id: id) != nil, terminals[id] == nil else { return }
            // Leftovers from a crash/kill would share this conversation.
            if !onMac { await reapLeftovers(id, in: containerName) }

            Log.info(.workspace, "launching \(session.agent.rawValue) terminal in “\(containerName)” at \(session.workdir)\(resumeID.map { " (resume \($0))" } ?? "")")
            // Claude: model/effort choice + the status feed (model/context/cost readout).
            var claudeOptions: SbxCommand.ClaudeOptions? = nil
            if session.agent == .claude {
                let root = controller.rootURL
                let script = ClaudeStatusFeed.prepare(root: root)
                claudeOptions = SbxCommand.ClaudeOptions(
                    model: controller.claudeModel,
                    effort: controller.claudeEffort,
                    statusScriptPath: script?.path(percentEncoded: false),
                    statusDir: script == nil ? nil : ClaudeStatusFeed.statusDir(root: root).path,
                    sessionID: id.uuidString,
                    sbxProxyAuth: account == nil && !onMac
                        ? await SbxClient.shared.hasAnthropicSecret(sandbox: containerName) : false)
            }
            // Paths as the agent sees them: the Mac's own on the Mac runner.
            let agentPath = { [controller] (path: String) in
                onMac ? path : controller.sandboxWorkdir(path, agent: session.containerAgentKind)
            }
            let trustRecord = ClaudeFolderTrust.record(home: controller.claudeHome(of: place), macsOwn: onMac && account == nil)
            if session.agent == .claude, !onMac {
                // Nothing waits for this launch while the question is up.
                SbxClient.launchSettled(id)
                await askToTrust(agentPath(session.workdir), folder: session.workdir, sandbox: containerName, record: trustRecord)
                SbxClient.launchBegan(id)
                guard !surfaces.isTornDown, controller.session(id: id) != nil, terminals[id] == nil else { return }
            }
            // Right before the terminal starts, so fewer other execs can show up beside its own.
            if !onMac { await runtime.prepareLaunch(id, containerName: containerName) }
            // Closed meanwhile (window, session), or started by another launch.
            guard !surfaces.isTornDown, controller.session(id: id) != nil, terminals[id] == nil else { return }
            let terminal = TerminalSession(
                sessionID: id, containerName: containerName, agent: session.agent,
                workdir: agentPath(session.workdir),
                theme: controller.theme,
                resumeID: resumeID,
                claude: claudeOptions,
                notifyDir: agentPath(AgentNotes.directory(root: controller.rootURL).path(percentEncoded: false)),
                home: controller.launchHome(for: session, agent: session.containerAgentKind).path(percentEncoded: false),
                macScript: onMac,
                claudeConfigDir: onMac && account != nil
                    ? controller.claudeHome(of: place).appending(path: ".claude").path(percentEncoded: false) : nil)
            // Not this pane's: the terminal moves to whichever pane shows it.
            if session.agent == .claude {
                surfaces.watchFolderTrust(id, workdir: agentPath(session.workdir), record: trustRecord, terminal: terminal)
            }
            terminal.onProcessExit = { [weak surfaces = self.surfaces] in surfaces?.runtime.terminalDidExit(id) }
            // A file link opens in Files, as a chat's do — never in its default app.
            terminal.onOpenFile = { [weak surfaces = self.surfaces] url in
                surfaces?.paneShowing(id)?.onOpenFileInFiles?(url, nil)
            }
            addTerminalView(terminal.view)
            terminals[id] = terminal
            // No `sbx exec` to find on the Mac: it's up now.
            if onMac { SbxClient.launchSettled(id) }
            runtime.terminalStarted(id)
            runtime.startTracking(session, resumeID: resumeID, launchTag: terminal.tag.pairs[1])

            surfaces.onLaunched(id)
        }
    }

    private func showOpenElsewhere(_ session: Session) {
        showStatus("“\(controller.displayName(of: session))” is open in another window on this folder.", busy: false)
    }

    /// The chat's Session Details (context, background tasks, connectors,
    /// environment), shown beside it when the person has it on.
    private func attachInspector(to view: ChatSessionView, chat: ChatSession, sessionID id: UUID) {
        let model = SessionInspectorModel(sessionID: id, chat: chat, workspace: controller)
        model.stopTask = { [weak chat] task in await chat?.stopBackgroundTask(task.id) ?? false }
        // Like the chat's own callbacks, none of these is this pane's.
        model.openWorkflow = { [controller, weak chat] run in
            let taskID = controller.backgroundTasks[id]?.first { $0.runID == run.id }?.id
            WorkflowWindowController.show(run, sessionID: id, workspace: controller,
                                          stop: taskID.map { tid in { await chat?.stopBackgroundTask(tid) ?? false } })
        }
        model.openSubagent = { [controller] info in SubagentWindowController.show(info, workspace: controller) }
        model.openTask = { [weak surfaces] _ in surfaces?.paneShowing(id)?.showBackgroundTasks() }
        model.showMCP = { [weak view] in view?.showMCPDetails() }
        view.setInspector(NSHostingView(rootView: SessionInspectorView(model: model)))
    }

    /// The session's prior history is gone — ask whether to start fresh.
    private func confirmStartFresh(_ session: Session) -> Bool {
        Alerts.confirm("Couldn’t restore “\(controller.displayName(of: session))”.", "This session’s \(session.agent.displayName) history "
                       + "is no longer available. Start a new session in its place?",
                       confirm: "New Session", style: .informational)
    }

    private func addTerminalView(_ tv: NSView) {
        tv.translatesAutoresizingMaskIntoConstraints = false
        tv.isHidden = true
        host.addSubview(tv)
        NSLayoutConstraint.activate([
            tv.topAnchor.constraint(equalTo: host.topAnchor),
            tv.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            tv.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            tv.bottomAnchor.constraint(equalTo: host.bottomAnchor),
        ])
    }

    @discardableResult
    func insertExternalItems(_ urls: [URL]) -> Bool {
        if let id = activeSessionID, let chat = chats[id], !chat.isHidden {
            chat.addAttachments(urls: urls)
            return true
        }
        guard let context = activeTerminalContext(),
              let text = terminalInput(for: urls, workdir: context.session.workdir),
              !text.isEmpty else { return false }
        context.view.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        return true
    }

    // MARK: Chat sessions

    /// A folder Claude hasn't been told to trust: Sandshell asks first, in
    /// terms of the sandbox, and records a yes. Otherwise Claude's own prompt
    /// comes up in the terminal. (On the Mac runner Claude asks itself: there
    /// it really is about your Mac.)
    private func askToTrust(_ workdir: String, folder: String, sandbox: String, record: URL) async {
        guard !AutomatedRun.isActive, ClaudeFolderTrust.isTrusted(workdir: workdir, record: record) == false else { return }
        let folder = URL(filePath: folder, directoryHint: .isDirectory)
        let question = ClaudeFolderTrust.question(folder: folder.lastPathComponent, sandbox: sandbox,
                                                  hooks: ClaudeFolderTrust.hasHooks(folder: folder))
        guard await Alerts.confirm(question.title, question.detail, confirm: "Trust Folder", cancel: "Not Now",
                                   style: .informational, in: view.window) else { return }
        let saved = ClaudeFolderTrust.trust(workdir, record: record)
        Log.info(.workspace, "trusted \(workdir) for Claude in “\(sandbox)”\(saved ? "" : " — couldn't save it, so Claude will ask")")
    }

    /// Whether an agent's transcripts land on the host (mounted config dir), so
    /// a resume id can be checked before it's tried.
    private static func transcriptsOnHost(_ agent: AgentKind, home: URL) -> Bool {
        switch agent {
        case .claude: true
        case .codex: FileManager.default.fileExists(atPath: home.appending(path: ".codex").path(percentEncoded: false))
        default: false
        }
    }

    /// Why a chat for `agent` can't work in `container` before launching it —
    /// no credential sbx's proxy could inject — or nil to go ahead. Claude keeps
    /// its own fallbacks (host login, inference gateway), so it's never blocked.
    private static func missingCredential(for agent: AgentKind, container: String, home: URL) async -> String? {
        guard agent != .claude, let service = ChatSession.credentialService(for: agent) else { return nil }
        if await SbxClient.shared.hasServiceSecret(service, sandbox: container) { return nil }
        // Codex also signs in from a host ~/.codex/auth.json (mounted when present).
        if agent == .codex,
           FileManager.default.fileExists(atPath: home.appending(path: ".codex/auth.json").path(percentEncoded: false)) {
            return nil
        }
        return ChatSession.credentialHelp(for: agent)
    }

    /// Bring the container up, then start the session's ACP agent and show its
    /// chat. Resumes the prior conversation when its transcript still exists.
    private func launchChat(_ session: Session) {
        let id = session.id
        if waitsToLeave(session) { return }
        if pending.contains(id) { return showStatus("Starting \(session.agent.displayName) chat…", busy: true) }
        guard chats[id] == nil else { return }
        if surfaces.isRunningElsewhere(id) { return showOpenElsewhere(session) }
        pending.insert(id)
        showStatus("Starting \(session.agent.displayName) chat…", busy: true)
        // Its `sbx exec` goes first: the window's background reads wait for it.
        SbxClient.launchBegan(id)
        Task { [weak self] in
            guard let self else { SbxClient.launchSettled(id); return }
            // Pending until the chat is registered: a second launch while this
            // one awaits would start another agent (and orphan one of them).
            // Once it is, the chat says when it's up.
            defer {
                pending.remove(id)
                if chats[id] == nil { SbxClient.launchSettled(id) }
            }
            // The Mac runner has no sandbox to bring up.
            let place = controller.place(of: session), accountName = controller.claudeAccount(of: place)
            let onMac = place.isMac
            let containerName = onMac ? MacAgent.placeName : await controller.ensureContainerReady(for: session.containerAgentKind)
            // The hold is for the launch itself, however long the sandbox took.
            SbxClient.launchBegan(id)
            // The window closed while the sandbox came up: reap nothing (another
            // window may have started this session since), start nothing.
            guard !surfaces.isTornDown else { return }
            guard let containerName else {
                let message = controller.lastError ?? "Failed to start the sandbox."
                surfaces.launchFailures[id] = message
                surfaces.onLaunched(id)
                return
            }
            guard let current = controller.session(id: id), current.isChat, chats[id] == nil,
                  controller.place(of: current) == place else { return }
            // Its folder moved while it last ran: its conversation comes along
            // now (the agent from then is gone: it closed before this launch).
            controller.settleConversation(id)
            var resumeID: String?
            if let tid = current.transcriptID,
               !Self.transcriptsOnHost(current.agent, home: controller.launchHome(for: current))
                || TranscriptReader.transcriptExists(agent: current.agent, workdir: current.workdir,
                                                     home: controller.launchHome(for: current), id: tid) {
                // An agent whose history stays in the sandbox (Gemini; Codex without
                // a host ~/.codex) can't be checked from here: try, and session/load
                // falls back to a fresh conversation if it's gone.
                resumeID = tid
            }
            Log.info(.workspace, "launching \(current.agent.rawValue) chat in “\(containerName)” at \(current.workdir)\(resumeID.map { " (resume \($0))" } ?? "")")
            var macLaunch: MacAgent.Launch?
            if onMac {
                do {
                    macLaunch = try await MacAgent.prepare(
                        agent: current.agent, workdir: current.workdir,
                        model: current.agent == .claude ? controller.claudeModel : nil,
                        claudeConfigDir: accountName == nil ? nil
                            : controller.claudeHome(of: place).appending(path: ".claude").path(percentEncoded: false),
                        tag: nil, notifyDir: AgentNotes.directory(root: controller.rootURL).path(percentEncoded: false),
                        onInstall: { [weak self] message in self?.showStatus(message, busy: true) })
                } catch {
                    surfaces.launchFailures[id] = error.localizedDescription
                    surfaces.onLaunched(id)
                    return
                }
            } else {
                await reapLeftovers(id, in: containerName, forChat: true)
            }
            // Its own Claude account signs in itself: the Mac's sign-in isn't handed in.
            let ownAccount = accountName != nil
            let proxyAuth = ownAccount || onMac ? false : await SbxClient.shared.hasAnthropicSecret(sandbox: containerName)
            let unavailable = onMac ? nil : await Self.missingCredential(for: current.agent, container: containerName,
                                                                         home: controller.home)
            // The window closed (or the session went) while the sandbox came up.
            guard !surfaces.isTornDown, controller.session(id: id)?.isChat == true, chats[id] == nil else { return }
            // Paths as the agent sees them: the Mac's own on the Mac runner.
            let agentPath = { [controller] (path: String) in onMac ? path : controller.sandboxWorkdir(path, agent: current.containerAgentKind) }
            let chat = ChatSession(title: current.agent.displayName, agent: current.agent,
                                   containerName: containerName,
                                   workdir: agentPath(current.workdir),
                                   home: controller.launchHome(for: current, agent: current.containerAgentKind).path,
                                   resumeID: resumeID, sbxProxyAuth: proxyAuth,
                                   sessionID: id, unavailable: unavailable,
                                   model: current.agent == .claude ? controller.claudeModel : nil,
                                   effort: current.agent == .claude ? controller.claudeEffort : nil,
                                   designBoard: controller.boardFolder(of: current).map { agentPath($0.path(percentEncoded: false)) })
            chat.macLaunch = macLaunch
            // Its account's email, remembered for where accounts are picked.
            chat.claudeAccount = accountName
            if current.agent == .claude {
                chat.onAccount = { [weak self] account in
                    // Its section's heading says who it is.
                    defer { (self?.view.window?.windowController as? MainWindowController)?.accountsChanged() }
                    guard !onMac else { return ClaudeAccounts.remember(account.summary, for: accountName) }
                    ClaudeAccounts.remember(account.summary, for: ClaudeAccounts.sandboxKey(containerName))
                    // The one sbx uses in every sandbox, unless this one has its own key.
                    Task {
                        guard await !SbxClient.shared.anthropicSecretScopes(sandbox: containerName).own else { return }
                        ClaudeAccounts.remember(account.summary, for: ClaudeAccounts.sharedSandboxKey)
                    }
                }
            }
            // `&` runs in the session's folder on the Mac.
            chat.macFolder = current.workdir
            // Its own Claude account: sbx's proxy would put a global Anthropic
            // credential on its requests, over the sign-in inside. Say so.
            if !onMac, let account = accountName, current.containerAgentKind == .claude {
                Task { [weak chat] in
                    let scopes = await SbxClient.shared.anthropicSecretScopes(sandbox: containerName)
                    guard scopes.global, !scopes.own, let chat else { return }
                    chat.warn(ClaudeAccounts.sandboxNote(account: account, sandbox: containerName))
                }
            }
            chat.notifyDir = agentPath(AgentNotes.directory(root: controller.rootURL).path(percentEncoded: false))
            chat.onSessionID = { [controller] sid in controller.setTranscriptID(id, sid) }
            chat.onClosed = { [controller] why in controller.setStopped(id, why) }
            chat.onUnexpectedExit = { [surfaces] in surfaces.onChatAgentExit(id) }
            chat.onWaitingChange = { [controller, weak chat] waiting in
                controller.setWaiting(id, waiting, for: chat?.waitingFor, ask: chat?.waitingAsk)
                // Answered (or cancelled): "needs you" is old news.
                if !waiting { NotificationManager.shared.withdrawNeedsInput(sessionID: id) }
            }
            chat.onPlanProgress = { [controller] progress in controller.setPlanProgress(id, progress) }
            chat.onNeedsInput = { [controller, surfaces] text in
                guard !surfaces.isVisible(id), let s = controller.session(id: id) else { return }
                NotificationManager.shared.sendNeedsInput(sessionID: id, agentName: s.agent.displayName,
                                                          sessionName: controller.displayName(of: s), text: text)
            }
            controller.setStopped(id, nil)
            chat.onSettled = { [weak surfaces = self.surfaces] in surfaces?.onChatSettled(id) }
            var lastPrompt: String?
            chat.onPrompt = { [controller] prompt in
                lastPrompt = prompt
                controller.autoName(id, from: prompt)
            }
            chat.onWorkingChange = { [controller, surfaces] working in
                let now = Date.now
                let transition = controller.reportActivity(id, working: working, lastWrite: now, at: now)
                // Same "finished" notification terminals send, when you're elsewhere.
                if transition.finishedWork, let s = controller.session(id: id), !surfaces.isVisible(id) {
                    NotificationManager.shared.sendWorkComplete(
                        sessionID: id, agentName: s.agent.displayName, sessionName: controller.displayName(of: s),
                        lastPrompt: lastPrompt, workSeconds: transition.workSeconds, workdir: s.workdir)
                }
            }
            let view = ChatSessionView(session: chat)
            view.applySendColor(sidebarHex: controller.rootProfile.sidebarHex, dark: theme.isDark)
            attachInspector(to: view, chat: chat, sessionID: id)
            // None of these is this pane's: the chat moves to whichever pane shows it.
            view.onReconnect = { [weak chat] in _ = chat?.onReconnect?() }
            chat.onReconnect = { [weak surfaces = self.surfaces] in
                guard let pane = surfaces?.paneShowing(id) else { return false }
                // After the page that asked has its answer: this closes it.
                Task { pane.reconnectChat(id) }
                return true
            }
            // Claude refused the sign-in: a terminal to sign in from, on the Mac or in its sandbox.
            view.onSignIn = { [weak view] in
                (view?.window?.windowController as? MainWindowController)?
                    .signInToClaude(account: accountName, sandbox: onMac ? nil : containerName)
            }
            // Its agent asking for a browser: asked above the composer too.
            chat.onBrowserAnswer = { [controller] allow in BrowserHub.hub(for: controller.rootURL).answer(allow) }
            let folderName = controller.rootURL.lastPathComponent
            chat.watchBrowserQuestion(controller.$browsers
                .map { $0[id]?.contains(where: \.isAsking) == true ? folderName : nil }.eraseToAnyPublisher())
            // Its sandbox waiting to reach a host: asked above the composer.
            if !onMac {
                chat.onNetworkAnswer = { [weak view] request, answer in
                    NetworkRequests.shared.answerAndTell(request, answer, in: view?.window)
                }
                view.onShowNetworkRequests = { NetworkRequestsWindowController.shared.show() }
                chat.watchNetworkRequests(NetworkRequests.shared.$pending
                    .map { $0.filter { $0.sandbox == containerName } }.eraseToAnyPublisher())
            }
            let placeText = { [weak controller, weak chat] () -> String? in
                guard let controller else { return nil }
                // Another agent's sign-in isn't its section's Claude account.
                let who = current.agent == .claude ? controller.accountTitle(place).text : chat?.account?.email
                return [who, place.runner.placeTitle].compactMap(\.self).joined(separator: " · ")
            }
            chat.placeText = placeText
            view.placeText = placeText
            // Claude's model and effort, picked under the composer, in its page
            // or on a device: this window applies them, shown in a pane or not.
            chat.applyClaudeModel = { [weak surfaces = self.surfaces] model in surfaces?.claudeModelPicked(id, model) }
            chat.applyClaudeEffort = { [weak surfaces = self.surfaces] level in surfaces?.claudeEffortPicked(id, level) }
            view.onOpenFile = { [weak surfaces = self.surfaces] url, line in
                surfaces?.paneShowing(id)?.onOpenFileInFiles?(url, line)
            }
            view.onShowArtboard = { [weak surfaces = self.surfaces] board, artboard in
                surfaces?.paneShowing(id)?.onShowArtboard?(board, artboard)
            }
            view.boardRoot = controller.rootURL
            view.onFork = { [controller] reply in
                if controller.forkChat(id, upTo: reply) == nil { NSSound.beep() }
            }
            view.sessionName = { [controller] in controller.displayName(id) }
            view.resolveFileURLs = { [weak view] urls in
                Self.materializeDroppedURLs(urls, workdir: current.workdir) { error in
                    Self.reportDropFailure(error, in: view?.window)
                }.map { URL(filePath: $0, directoryHint: .checkFileSystem) }
            }
            addTerminalView(view)
            chats[id] = view
            controller.setLive(id, true)
            chat.start()
            surfaces.onLaunched(id)
            // The message goes when the agent is ready; the composer's part
            // stays there to be looked over.
            let draft = drafts.removeValue(forKey: id)
            view.restoreDraft(carryingQueued: draft?.message.isEmpty == false)
            if let draft {
                if !draft.message.isEmpty {
                    view.applyDraft(text: draft.message.text, urls: draft.message.urls,
                                    attachments: draft.message.attachments, send: true)
                }
                if !draft.composer.isEmpty {
                    view.applyDraft(text: draft.composer.text, urls: draft.composer.urls,
                                    attachments: draft.composer.attachments, send: false)
                }
            }
        }
    }

    /// Files dropped on a session's sidebar row: a chat gets them as
    /// attachments (now, or once it starts); a live terminal gets their paths.
    func dropFiles(_ urls: [URL], on id: UUID) {
        guard let session = controller.session(id: id) else { return }
        if session.isChat {
            queueDraft("", urls: urls, send: false, for: id)
        } else if activeSessionID == id {
            insertExternalItems(urls)
        }
    }

    /// Files dragged elsewhere in the window that would land here: a chat
    /// shows where ("Drop to attach"), as when they're over it.
    func showFileDrop(_ shown: Bool, for id: UUID) {
        let zone = shown && activeSessionID == id && chats[id] != nil
        if attachDropZone.isHidden == zone { attachDropZone.isHidden = !zone }
    }

    /// Ask the session's agent for a change: sent in a chat; typed (not
    /// entered) into a terminal agent's prompt.
    func askAgent(_ text: String, on id: UUID) {
        guard let session = controller.session(id: id) else { return }
        if session.isChat {
            queueDraft(text, urls: [], send: true, for: id)
        } else if activeSessionID == id, let context = activeTerminalContext() {
            context.view.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        }
    }

    /// Put a draft into the session's chat — now if it's open, else when it
    /// starts (with whatever was already waiting for it).
    func queueDraft(_ text: String, urls: [URL], send: Bool, for id: UUID) {
        if let chat = chats[id] { return chat.applyDraft(text: text, urls: urls, send: send) }
        drafts[id, default: ChatDraft()].add(text: text, urls: urls, send: send)
    }

    private func showChat(_ id: UUID, _ chat: ChatSessionView) {
        // `refresh` runs on every revision (another chat named, a store change
        // from another window): a chat already up here keeps the keyboard where
        // you put it — a card's text field, the sidebar, the Files editor.
        let alreadyShown = activeSessionID == id && chat.superview === host && !chat.isHidden
        adopt(chat)
        hideHostContents(except: chat)
        chat.isHidden = false
        guard let session = controller.session(id: id) else { return }
        activeSessionID = id
        configureHeader(session)
        updateHeaderStatus(id)
        frameView.isHidden = false
        restartButton.isHidden = true
        spinner.stopAnimation(nil)
        statusStack.isHidden = true
        kitBannerContextActive = true
        updateKitBanner()
        if isFocused, !alreadyShown { chat.focusComposer() }
    }

    // MARK: Reconnecting chats

    /// A shown chat's agent exited on its own. While the Mac sleeps, wait for
    /// the wake; otherwise relaunch it (sandbox up, conversation resumed).
    func chatAgentExited(_ id: UUID) {
        guard !SystemSleep.isAsleep, shownSession == id else { return }
        _ = autoReconnect(id)
    }

    /// After a wake: the shown chat, if its agent died meanwhile.
    @objc private func systemDidWake() {
        guard let id = shownSession, chats[id]?.session.needsReconnect == true else { return }
        _ = autoReconnect(id)
    }

    /// Reconnect without being asked, at most once a minute per chat (a chat
    /// whose agent keeps dying waits for the Reconnect button instead).
    private func autoReconnect(_ id: UUID) -> Bool {
        if let last = surfaces.lastAutoReconnect[id], Date.now.timeIntervalSince(last) < 60 { return false }
        surfaces.lastAutoReconnect[id] = .now
        reconnectChat(id)
        return true
    }

    /// What switching to Terminal and back did by hand: drop the dead chat and
    /// launch it again, resuming its conversation.
    func reconnectChat(_ id: UUID) {
        guard let session = controller.session(id: id), session.isChat, !pending.contains(id) else { return }
        Log.info(.workspace, "reconnecting chat “\(session.name)”")
        closeChat(id)   // (a message waiting to go goes from the new agent)
        surfaces.launchFailures[id] = nil
        launchChat(session)
    }

    /// Before (re)launching a session: end anything a crash, kill or earlier
    /// launch of it left running — by its own tag and, for a chat that ran on
    /// a warm spare, by that spare's. A session this run just made has none.
    /// `forChat`: spare a chat's agent left running (held), for the launch to take up.
    private func reapLeftovers(_ id: UUID, in container: String, forChat: Bool = false) async {
        if !SbxClient.takeFirstLaunch(id) {
            await SbxClient.reapSessionProcessesAndWait(container: container, match: "SANDSHELL_SESSION=\(id.uuidString)",
                                                        sparing: forChat ? SbxCommand.holdMarker : nil)
        }
        if let match = surfaces.leftoverProcesses.removeValue(forKey: id) {
            await SbxClient.reapSessionProcessesAndWait(container: container, match: match)
        }
    }

    private func closeChat(_ id: UUID) { surfaces.closeChat(id) }

    /// Tear down a session's terminal (e.g. when it switches to chat).
    private func dropTerminal(_ id: UUID) { surfaces.dropTerminal(id) }

    // MARK: Teardown

    private func pruneClosed() {
        let existing = Set(controller.orderedSessions.map(\.id))
        for id in chats.keys where !existing.contains(id) { closeChat(id) }
        for id in terminals.keys where !existing.contains(id) { dropTerminal(id) }
        runtime.forgetExits(except: existing)   // a stopped one's too (its terminal is gone)
    }

    /// The pane closed (its sessions live on in other panes): stop its timer,
    /// event monitor and its session's search window, but leave the shared
    /// terminals (and the other sessions' search windows) alone.
    func paneClosed() {
        titleStrip.stop()
        if let m = pasteEventMonitor { NSEvent.removeMonitor(m); pasteEventMonitor = nil }
        if let id = shownSession {
            searchWindows[id]?.close()
            searchWindows[id] = nil
        }
    }

    /// Tear down every terminal when the window closes — kills each session's
    /// `sbx exec` (libghostty closes the PTY on surface teardown) and removes its
    /// temp launch script. Without this, closing a window leaks the scripts.
    func teardown() {
        surfaces.isTornDown = true
        titleStrip.stop()
        if let m = pasteEventMonitor { NSEvent.removeMonitor(m); pasteEventMonitor = nil }
        for wc in searchWindows.values { wc.close() }
        searchWindows.removeAll()
        let ran = Set(chats.keys).union(terminals.keys).union(pending)
        for id in Array(chats.keys) { surfaces.closeChat(id, detaching: true) }
        for id in Array(terminals.keys) { dropTerminal(id) }
        runtime.stopAll()
        surfaces.releasedToOthers(ran)
    }

    /// Sessions whose sandbox is being rebuilt (other sandboxes' keep running).
    private func dropRebuildingSessions() {
        func rebuilding(_ id: UUID) -> Bool {
            guard let session = controller.session(id: id) else { return true }
            return !controller.runsOnMac(session) && controller.containerPhases[session.containerAgentKind] == .rebuilding
        }
        for id in chats.keys.filter(rebuilding) { closeChat(id) }
        for id in terminals.keys.filter(rebuilding) { dropTerminal(id) }
    }
}

// MARK: - Terminal Key Equivalents

extension TerminalStackController {
    /// What the pane takes from a focused terminal before it sees the key.
    enum TerminalKeyIntercept: Equatable { case paste, search }

    /// Plain ⌘V (files and images) and ⌘F (search) only: ⌥⌘F (Filter
    /// Sessions), ⌃⌘F (Full Screen) and the like belong to the menu, though
    /// `charactersIgnoringModifiers` reads "f" for them too.
    static func terminalKeyIntercept(for event: NSEvent) -> TerminalKeyIntercept? {
        guard event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command else { return nil }
        switch event.charactersIgnoringModifiers {
        case "v": return .paste
        case "f": return .search
        default: return nil
        }
    }

    /// Central dispatch for Cmd+key intercepts. Returns nil to consume the event,
    /// or the original event to pass it through to the focused terminal view.
    private func handleTerminalKeyEquivalent(_ event: NSEvent) -> NSEvent? {
        guard let intercept = Self.terminalKeyIntercept(for: event),
              let id = activeSessionID,
              let tv = terminals[id]?.view,
              tv.window?.isKeyWindow == true,
              tv.window?.firstResponder === tv else { return event }
        switch intercept {
        case .paste: return handlePaste(event, id: id, tv: tv)
        case .search: openSearch(for: id, tv: tv); return nil
        }
    }

    // MARK: Pasteboard / Drag Input

    private struct TerminalContext {
        var id: UUID
        var session: Session
        var view: AppTerminalView
    }

    private func activeTerminalContext() -> TerminalContext? {
        guard let id = activeSessionID,
              let session = controller.session(id: id),
              let view = terminals[id]?.view else { return nil }
        return TerminalContext(id: id, session: session, view: view)
    }

    private func handlePaste(_ event: NSEvent, id: UUID, tv: AppTerminalView) -> NSEvent? {
        guard let session = controller.session(id: id),
              shouldInterceptPasteboard(NSPasteboard.general) else { return event }
        if pasteImages(NSPasteboard.general, session: session, into: tv) { return nil }
        guard let text = terminalInput(from: NSPasteboard.general, workdir: session.workdir),
              !text.isEmpty else { return event }
        tv.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        return nil
    }

    private func canInsertPasteboard(_ pasteboard: NSPasteboard) -> Bool {
        if let id = activeSessionID, chats[id] != nil {
            return pasteboard.availableType(from: [.fileURL, .tiff, .png]) != nil
        }
        return activeTerminalContext() != nil && pasteboard.availableType(from: Self.terminalPasteboardTypes) != nil
    }

    @discardableResult
    private func insertPasteboard(_ pasteboard: NSPasteboard) -> Bool {
        if let id = activeSessionID, let chat = chats[id] { return chat.addAttachments(from: pasteboard) }
        guard let context = activeTerminalContext() else { return false }
        if pasteImages(pasteboard, session: context.session, into: context.view) { return true }
        guard let text = terminalInput(from: pasteboard, workdir: context.session.workdir),
              !text.isEmpty else { return false }
        context.view.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        return true
    }

    private func shouldInterceptPasteboard(_ pasteboard: NSPasteboard) -> Bool {
        pasteboard.availableType(from: [.fileURL, .URL, .tiff, .png]) != nil
    }

    private func terminalInput(from pasteboard: NSPasteboard, workdir: String) -> String? {
        if let urls = pasteboardFileURLs(pasteboard), !urls.isEmpty {
            return terminalInput(for: urls, workdir: workdir)
        }
        if let urlString = pasteboard.string(forType: .URL), !urlString.isEmpty {
            return urlString
        }
        if let images = pasteboard.readObjects(forClasses: [NSImage.self], options: nil) as? [NSImage],
           !images.isEmpty {
            let now = Int(Date.now.timeIntervalSince1970)
            let paths = images.compactMap(Self.png).enumerated().compactMap { i, png in
                saveClipboardImage(png, named: "paste-\(now)-\(i).png", workdir: workdir)
            }
            return paths.isEmpty ? nil : paths.map(SbxCommand.shellQuote).joined(separator: " ")
        }
        if let string = pasteboard.string(forType: .string), !string.isEmpty {
            return string
        }
        return nil
    }

    private func pasteboardFileURLs(_ pasteboard: NSPasteboard) -> [URL]? {
        if let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            return urls
        }
        guard let raw = pasteboard.string(forType: .fileURL),
              let url = URL(string: raw), url.isFileURL else { return nil }
        return [url]
    }

    private func terminalInput(for urls: [URL], workdir: String) -> String? {
        let paths = Self.materializeDroppedURLs(urls, workdir: workdir) { [weak self] error in
            Self.reportDropFailure(error, in: self?.view.window)
        }
        guard !paths.isEmpty else { return nil }
        return paths.map(SbxCommand.shellQuote).joined(separator: " ")
    }

    /// Images pasted into a terminal: Claude Code reads the clipboard of the
    /// machine it runs on, which can't see the Mac's, so each image is written
    /// into the sandbox's own /tmp and its path typed (a moment later). Only if
    /// that fails does it land in the project's `.sbx/`. False: no images here.
    private func pasteImages(_ pasteboard: NSPasteboard, session: Session, into tv: AppTerminalView) -> Bool {
        guard pasteboardFileURLs(pasteboard) == nil, pasteboard.string(forType: .URL) == nil,
              let images = pasteboard.readObjects(forClasses: [NSImage.self], options: nil) as? [NSImage],
              !images.isEmpty else { return false }
        let pngs = images.compactMap(Self.png)
        guard !pngs.isEmpty else { return false }
        // (On this Mac there's no sandbox to write into: the project's.)
        let container = controller.runsOnMac(session) ? nil : controller.containerName(for: session.containerAgentKind)
        let workdir = session.workdir
        Task { [weak self, weak tv] in
            var paths: [String] = []
            for (i, png) in pngs.enumerated() {
                let name = "paste-\(Int(Date.now.timeIntervalSince1970))-\(i).png"
                if let container, await SbxClient.writePaste(png, named: name, container: container) {
                    paths.append(SbxClient.pasteDirectory + "/" + name)
                } else if let path = self?.saveClipboardImage(png, named: name, workdir: workdir) {
                    if let container { Log.info(.app, "image paste: couldn't write into “\(container)”; saved to the project instead") }
                    paths.append(path)
                }
            }
            guard !paths.isEmpty else {
                // Neither the sandbox nor the project took it: the ⌘V did nothing.
                if tv != nil { NSSound.beep() }
                return
            }
            tv?.insertText(paths.map(SbxCommand.shellQuote).joined(separator: " "),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        return true
    }

    private static func png(_ image: NSImage) -> Data? {
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }

    /// `.sbx/` in the session's folder (shared with the sandbox): where a pasted
    /// image goes on this Mac, or when the sandbox's own /tmp won't take it.
    private func saveClipboardImage(_ png: Data, named name: String, workdir: String) -> String? {
        let sbxDir = URL(filePath: workdir, directoryHint: .isDirectory).appending(path: ".sbx")
        do {
            try FileManager.default.createDirectory(at: sbxDir, withIntermediateDirectories: true)
        } catch {
            Log.error(.app, "image paste: failed to create .sbx dir: \(error)")
            return nil
        }
        pruneStalePastes(in: sbxDir)
        let url = sbxDir.appending(path: name)
        do {
            try png.write(to: url)
            return url.path(percentEncoded: false)
        } catch {
            Log.error(.app, "image paste: failed to write \(url.path(percentEncoded: false)): \(error)")
            return nil
        }
    }

    /// Files dropped or pasted into a session, copied into its folder's
    /// `.sbx/drops` (which the sandbox sees). One that can't be copied — or
    /// every one, when `.sbx/drops` can't be made — keeps its host path, and
    /// `onFailure` hears why (once a call).
    static func materializeDroppedURLs(_ urls: [URL], workdir: String,
                                       onFailure: (any Error) -> Void) -> [String] {
        let dropDir = URL(filePath: workdir, directoryHint: .isDirectory)
            .appending(path: ".sbx/drops", directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: dropDir, withIntermediateDirectories: true)
        } catch {
            Log.error(.app, "drop: failed to create \(dropDir.path): \(error)")
            onFailure(error)
            return urls.map(\.path)
        }
        var failure: (any Error)?
        let paths = urls.compactMap { url in
            guard FileManager.default.fileExists(atPath: url.path) else {
                return url.path
            }
            let destination = uniqueDestination(for: url.lastPathComponent, in: dropDir)
            do {
                if url.standardizedFileURL.path != destination.standardizedFileURL.path {
                    try FileManager.default.copyItem(at: url, to: destination)
                    recordProvenance(source: url, destination: destination, in: dropDir)
                }
                return destination.path(percentEncoded: false)
            } catch {
                Log.error(.app, "drop: failed to copy \(url.path) to \(destination.path(percentEncoded: false)): \(error)")
                failure = failure ?? error
                return url.path
            }
        }
        if let failure { onFailure(failure) }
        return paths
    }

    /// Dropped or pasted files couldn't be copied where the sandbox sees them:
    /// say so, as one sheet. A chat resolves its attachments a file at a time
    /// (and again on send), so a sheet already up has said it.
    private static func reportDropFailure(_ error: any Error, in window: NSWindow?) {
        guard let window else { return NSSound.beep() }
        guard window.attachedSheet == nil else { return }
        Alerts.inform("Couldn’t copy the files into the session’s folder",
                      error.localizedDescription + " The agent may not be able to read them.",
                      style: .warning, in: window)
    }

    // Append an entry to .sbx/drops/.provenance so tools can trace each file back
    // to the path it was dragged from. The file is a JSON object keyed by the
    // destination filename; existing entries are preserved across drops.
    private static func recordProvenance(source: URL, destination: URL, in dropDir: URL) {
        let provenanceURL = dropDir.appending(path: ".provenance")
        var entries: [String: [String: String]] = [:]
        if let data = try? Data(contentsOf: provenanceURL),
           let existing = try? JSONSerialization.jsonObject(with: data) as? [String: [String: String]] {
            entries = existing
        }
        entries[destination.lastPathComponent] = [
            "source": source.path,
            "droppedAt": Date.now.ISO8601Format(),
        ]
        guard let data = try? JSONSerialization.data(
            withJSONObject: entries, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: provenanceURL)
    }

    private static func uniqueDestination(for filename: String, in directory: URL) -> URL {
        let base = filename.isEmpty ? "item" : filename
        let original = directory.appending(path: base)
        if !FileManager.default.fileExists(atPath: original.path(percentEncoded: false)) { return original }
        let ext = original.pathExtension
        let stem = original.deletingPathExtension().lastPathComponent
        for index in 1..<10_000 {
            let name = ext.isEmpty ? "\(stem)-\(index)" : "\(stem)-\(index).\(ext)"
            let candidate = directory.appending(path: name)
            if !FileManager.default.fileExists(atPath: candidate.path(percentEncoded: false)) { return candidate }
        }
        return directory.appending(path: "\(UUID().uuidString)-\(base)")
    }

    /// Delete paste-*.png files in `.sbx/` that are older than 7 days so the
    /// folder doesn't grow unbounded across sessions.
    private func pruneStalePastes(in dir: URL) {
        let cutoff = Date.now.addingTimeInterval(-7 * 24 * 3600)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.creationDateKey]) else { return }
        for entry in entries where entry.lastPathComponent.hasPrefix("paste-")
                                && entry.pathExtension == "png" {
            guard let created = (try? entry.resourceValues(forKeys: [.creationDateKey]))?
                .creationDate, created < cutoff else { continue }
            try? FileManager.default.removeItem(at: entry)
        }
    }

    // MARK: Terminal Search (Cmd+F)

    /// Open (or bring to front and refresh) a search window for this session.
    /// Extracts the full terminal scrollback via select-all + copy, then restores
    /// the clipboard so the user's prior contents are unaffected.
    private func openSearch(for id: UUID, tv: AppTerminalView) {
        guard let session = controller.session(id: id) else { return }

        // select_all is synchronous through the ghostty C library; give the run
        // loop one tick before reading back the selection via copy.
        tv.selectAll(nil)
        Task { [weak self] in
            guard let self else { return }
            let text = self.extractAndRestoreClipboard(from: tv)

            if let wc = self.searchWindows[id] {
                if let text { wc.loadText(text) }
                wc.window?.makeKeyAndOrderFront(nil)
                return
            }
            let wc = TerminalSearchWindowController(sessionName: self.controller.displayName(of: session))
            // The session's, not this pane's (which may close first).
            wc.onClose = { [weak surfaces = self.surfaces] in surfaces?.searchWindows[id] = nil }
            if let text { wc.loadText(text) }
            wc.showWindow(nil)
            self.searchWindows[id] = wc
        }
    }

    /// Copy the terminal's current selection to the clipboard, read the text,
    /// then restore the clipboard to its prior contents. Returns the text, or
    /// nil if the terminal has no selection or the copy fails.
    private func extractAndRestoreClipboard(from tv: AppTerminalView) -> String? {
        let pb = NSPasteboard.general
        let changeCount = pb.changeCount
        let saved = pb.snapshotItems()   // before we clobber it
        let text = tv.copySelectedTextToPasteboard() ? pb.string(forType: .string) : nil
        pb.restore(saved)
        PasteboardURLWatcher.shared.ignoreRestore(since: changeCount)
        return text
    }
}

/// A layer-backed container that reports when its effective appearance changes,
/// so the detail pane can re-resolve theme colors against the authoritative
/// window appearance (rather than racing the launch-time resolution).
private final class AppearanceReactiveView: NSView {
    var onAppearanceChange: ((NSAppearance) -> Void)?
    var onPasteboardDrag: ((NSPasteboard) -> Bool)?
    var onPasteboardDrop: ((NSPasteboard) -> Bool)?
    /// A drag of files/text left or ended (not a session's: the pane tree's).
    var onPasteboardDragEnd: (() -> Void)?

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange?(effectiveAppearance)
    }

    /// A session from the sidebar is the pane tree's to place (beside this
    /// pane, or in it): it carries its folder as text too, which this view
    /// would otherwise take — and an empty pane refuse.
    private var paneTree: PaneDropContainer? {
        sequence(first: superview, next: { $0?.superview }).lazy.compactMap { $0 as? PaneDropContainer }.first
    }
    private static func isSession(_ sender: NSDraggingInfo?) -> Bool {
        sender?.draggingPasteboard.types?.contains(.sandshellSession) == true
    }

    /// Files this pane can't take (it shows a canvas, or nothing yet): the
    /// window's, which gives them to its current session.
    private var windowDrop: TrafficLightInsetWindow? { window as? TrafficLightInsetWindow }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        if Self.isSession(sender), let tree = paneTree { return tree.draggingEntered(sender) }
        return pasteboardDragMoved(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        if Self.isSession(sender), let tree = paneTree { return tree.draggingUpdated(sender) }
        return pasteboardDragMoved(sender)
    }

    private func pasteboardDragMoved(_ sender: NSDraggingInfo) -> NSDragOperation {
        if onPasteboardDrag?(sender.draggingPasteboard) == true {
            windowDrop?.draggingExited(sender)
            return .copy
        }
        return windowDrop?.draggingUpdated(sender) ?? []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        if Self.isSession(sender), let tree = paneTree { return tree.draggingExited(sender) }
        onPasteboardDragEnd?()
        windowDrop?.draggingExited(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        if Self.isSession(sender), let tree = paneTree { return tree.performDragOperation(sender) }
        if onPasteboardDrop?(sender.draggingPasteboard) == true { return true }
        return windowDrop?.performDragOperation(sender) ?? false
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        if Self.isSession(sender), let tree = paneTree { return tree.concludeDragOperation(sender) }
        onPasteboardDragEnd?()
        windowDrop?.concludeDragOperation(sender)
    }
}

extension TerminalStackController: NSToolbarItemValidation {
    /// Reveal/stop/restart are actionable only when a session is active; the
    /// Chat/Terminal toggle only for agents that can chat (`SbxCommand.supportsACP`),
    /// and it shows the mode you'd switch *to*.
    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        guard let action = item.action else { return false }
        guard action == #selector(toggleChatClicked) else { return canPerformSessionAction(action) }
        let label = chatToggleTitle
        let isChat = label == "Show as Terminal"
        if item.label != label {
            item.label = label
            item.paletteLabel = "Chat / Terminal"
            item.toolTip = label
            item.image = NSImage(systemSymbolName: isChat ? "terminal" : "bubble.left.and.text.bubble.right",
                                 accessibilityDescription: label)
        }
        return canPerformSessionAction(action)
    }

    /// Whether a session action (toolbar, Session menu) applies to what this pane shows.
    func canPerformSessionAction(_ action: Selector) -> Bool {
        switch action {
        case #selector(revealInFinderClicked): return activeSessionID != nil
        case #selector(toggleChatClicked):
            return activeSessionID.flatMap { controller.session(id: $0) }.map { SbxCommand.supportsACP($0.agent) } ?? false
        case #selector(stopClicked):
            guard let id = activeSessionID else { return false }
            if let chat = chats[id] { return chat.session.phase == .running }
            return terminals[id] != nil
        default: return activeSessionID != nil
        }
    }

    /// The Chat ⇄ Terminal command's name: the mode it switches to.
    var chatToggleTitle: String {
        activeSessionID.flatMap { controller.session(id: $0) }?.isChat == true ? "Show as Terminal" : "Show as Chat"
    }
}

#if DEBUG
extension TerminalStackController {
    /// Self-test: the strip's design (a design's chat or board), and its Close.
    var debugStripShown: PaneStripView.Shown? { titleStrip.shown }
    var debugCanClose: Bool { titleStrip.canClose }

    /// Self-test: whether the runtime saw `id`'s terminal exit.
    func debugIsExited(_ id: UUID) -> Bool { runtime.isExited(id) }

    /// Self-test: the status the pane shows instead of a session, if any.
    var debugStatusText: String? { statusStack.isHidden ? nil : statusLabel.stringValue }

    func debugShowLaunchFailure(_ message: String) { showLaunchFailure(message) }
    /// The launch failure's Turn Off button, when shown (its title).
    var debugTurnOffKitsTitle: String? {
        failureActions.isHidden || turnOffKitsButton.isHidden ? nil : turnOffKitsButton.title
    }
    func debugTurnOffKits() { turnOffKitsForFailure() }
    /// Self-test: paste from `pasteboard` into the shown terminal (as ⌘V would).
    func debugPaste(_ pasteboard: NSPasteboard) -> Bool { insertPasteboard(pasteboard) }

    /// Self-test: what the title strip shows, its controls' frames in the pane's coordinates.
    var debugStrip: PaneStripView.DebugState {
        view.layoutSubtreeIfNeeded()
        return titleStrip.debugState(in: view)
    }

    /// Self-test: the ⋯ menu's items.
    var debugStripMoreMenu: [String] { titleStrip.debugMoreMenuTitles }

    /// Self-test: the strip as it would be for `session` (its view switch), without launching it.
    func debugConfigureStrip(for session: Session) { titleStrip.setViewMode(PaneViewMode.current(for: session)) }

    /// Self-test: snapshot of the strip alone.
    var debugStripView: NSView { titleStrip }
}
#endif

/// How often a terminal asks whether its sbx exec still runs (a curl to the
/// sbx socket each time): every second for half a minute after it's found
/// (a launch that fails, fails then), then every 5 s. Its PTY closing says
/// it ended too.
enum ExecPollSchedule {
    static let quickFor: TimeInterval = 30
    static let every: TimeInterval = 5

    static func isDue(claimedAt: Date, lastPoll: Date?, now: Date = .now) -> Bool {
        guard let lastPoll, now.timeIntervalSince(claimedAt) > quickFor else { return true }
        return now.timeIntervalSince(lastPoll) >= every - 0.5
    }
}
