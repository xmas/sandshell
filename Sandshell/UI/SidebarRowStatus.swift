import AppKit
import Combine
import SwiftUI

/// What a session row's second line says — one grammar for every row:
/// `<glyph> <StatusWord> · <detail>` — and the rest of the row that follows
/// from the session's state (its time, its title's weight and colour, whether
/// the first instruction shows). Pure: the cell only draws it.
struct SessionRowStatus: Equatable {
    /// The states a session row can be in.
    enum State: Equatable, CaseIterable, Sendable {
        /// A question or a permission is waiting on the person.
        case needsYou
        case working
        /// Finished since the person last looked.
        case finishedUnread
        /// Finished, and seen.
        case finishedSeen
        /// Its agent exited or was stopped (`SessionRuntime.stoppedReason`).
        case stopped
        /// Running, waiting for a message: nothing new since it started.
        case ready
        /// Not running (not started since launch, or closed).
        case idle
    }

    /// What's drawn before the word: a 7 pt dot (at 45 % for `dimDot`), or
    /// the 10 pt spinner — the only animated thing in a row.
    enum Glyph: Equatable, Sendable { case dot, dimDot, spinner }

    /// The status colour, by role (`SidebarPalette.color(for:)` resolves it).
    enum Tone: Equatable, Sendable { case needsYou, working, fresh, live, muted, error }

    let state: State
    let word: String
    let detail: String?

    var glyph: Glyph {
        switch state {
        case .working: .spinner
        case .finishedSeen, .idle: .dimDot
        case .needsYou, .finishedUnread, .stopped, .ready: .dot
        }
    }

    var tone: Tone {
        switch state {
        case .needsYou: .needsYou
        case .working: .working
        case .finishedUnread: .fresh
        case .stopped: .error
        case .ready: .live
        case .finishedSeen, .idle: .muted
        }
    }

    /// Its agent is running: live, or busy with a turn or a question.
    func isRunning(live: Bool) -> Bool { live || [.needsYou, .working, .ready].contains(state) }

    /// The time's colour: the status colour while it works or waits, the
    /// title's when unread, muted otherwise.
    var timeTone: TimeTone {
        switch state {
        case .needsYou: .status(.needsYou)
        case .working: .status(.working)
        case .finishedUnread: .foreground
        case .finishedSeen, .stopped, .ready, .idle: .muted
        }
    }
    enum TimeTone: Equatable, Sendable { case status(Tone), foreground, muted }

    // MARK: From the runtime

    static func state(of runtime: SessionRuntime?) -> State {
        guard let rt = runtime else { return .idle }
        if rt.stoppedReason != nil { return .stopped }
        if rt.isWaiting { return .needsYou }
        if rt.status == .working { return .working }
        if rt.isUnread { return .finishedUnread }
        if rt.workSecondsCompleted > 0 { return .finishedSeen }
        return rt.isLive ? .ready : .idle
    }

    /// The row's status for `runtime` (nil: not run since launch).
    /// `planOnOwnLine`: the card lists the plan's steps, so a working row's
    /// detail is how far it's got ("3 of 5") rather than "3/5".
    static func of(_ runtime: SessionRuntime?, agent: AgentKind, planOnOwnLine: Bool = false) -> SessionRowStatus {
        let state = state(of: runtime)
        let model = runtime?.claudeStatus?.model?.displayName.nonEmpty
        switch state {
        case .needsYou:
            return .init(state: state, word: "Needs you", detail: runtime?.waitingFor?.nonEmpty)
        case .working:
            // How far through its plan, when the turn has one ("3/6"): what
            // changes as it works, where the model doesn't.
            let plan = runtime?.planProgress
            return .init(state: state, word: "Working", detail: (planOnOwnLine ? plan?.count : plan?.compact) ?? model)
        case .finishedUnread, .finishedSeen:
            let worked = (runtime?.workSecondsCompleted ?? 0) >= 1
                ? "worked \(Format.workTime(runtime?.workSecondsCompleted ?? 0))" : nil
            let detail = [worked, model].compactMap { $0 }.joined(separator: " · ")
            return .init(state: state, word: "Finished", detail: detail.nonEmpty)
        case .stopped:
            let reason = runtime?.stoppedReason?.split(whereSeparator: \.isNewline).first.map(String.init)
            return .init(state: state, word: "Stopped", detail: reason?.nonEmpty)
        case .ready:
            return .init(state: state, word: "Ready", detail: agent == .claude ? model : agent.displayName)
        case .idle:
            // The badge says which agent; a non-Claude one says what it is ("Shell").
            return .init(state: state, word: "Not running", detail: agent == .claude ? nil : agent.displayName)
        }
    }

    /// Sort rank for `SessionOrder.arrange`: whatever needs you first, then
    /// what's working, then the rest (by activity).
    static func rank(_ runtime: SessionRuntime?) -> Int {
        switch state(of: runtime) {
        case .needsYou: 0
        case .working: 1
        default: 2
        }
    }

    // MARK: Time

    /// The right-hand time: the live elapsed `m:ss` of the turn while it
    /// works, else how long ago it was last active ("3m"); nil if never.
    static func time(_ runtime: SessionRuntime?, lastActivity: Date?, now: Date = .now) -> String? {
        if state(of: runtime) == .working, let rt = runtime {
            let seconds = rt.workingSince.map { now.timeIntervalSince($0) } ?? rt.liveWorkSeconds(at: now)
            return elapsed(seconds)
        }
        return lastActivity.map { ago($0, now: now) }
    }

    /// 252 → "4:12", 3725 → "1:02:05".
    static func elapsed(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        let (h, m, sec) = (s / 3600, (s % 3600) / 60, s % 60)
        let two = { (n: Int) in n < 10 ? "0\(n)" : "\(n)" }
        return h > 0 ? "\(h):\(two(m)):\(two(sec))" : "\(m):\(two(sec))"
    }

    /// `Format.ago` without its " ago" — the time column says it: "3m", "2d", "now".
    static func ago(_ date: Date, now: Date = .now) -> String {
        let text = Format.ago(date, now: now)
        if text == "just now" { return "now" }
        return text.hasSuffix(" ago") ? String(text.dropLast(4)) : text
    }

    // MARK: The Chat row, and a folded name

    /// The status in a word or two, at the end of the chat's row: "Working ·
    /// 3/6", "Finished 4m", "Needs you"; not running: when it last did ("3d").
    func brief(plan: String?, ago: String?) -> String {
        switch state {
        case .needsYou: "Needs you"
        case .working: plan.map { "Working · \($0)" } ?? "Working"
        case .finishedUnread, .finishedSeen: ago.map { "Finished \($0)" } ?? "Finished"
        case .stopped: "Stopped"
        case .ready: "Ready"
        case .idle: ago ?? ""
        }
    }

    /// The chat's mark on the line. `appInUse`: the spinner is on the app the
    /// agent is working on instead.
    func mark(appInUse: Bool) -> SidebarMark? {
        switch state {
        case .needsYou: .needsYou
        case .working: appInUse ? nil : .working
        case .finishedUnread: .new
        case .stopped: .stopped
        case .finishedSeen, .ready, .idle: nil
        }
    }

    // MARK: The card's detail

    /// What a card shows under its status line: what it asks while it needs
    /// you; the plan's steps around where it is while it works; and what you
    /// sent it lately, in quotes (two beside a plan or a question, else three).
    struct Card: Equatable, Sendable {
        var ask: String?
        var steps: [PlanProgress.Step] = []
        var prompts: [String] = []

        var isEmpty: Bool { ask == nil && steps.isEmpty && prompts.isEmpty }
        /// Its lines below the status: the row is measured by them.
        var shape: [Int] { [ask == nil ? 0 : 1, steps.count, prompts.count] }
    }

    /// `runtime`'s card detail, with `prompts` (the session's recent ones,
    /// newest first). Comfortable density only.
    static func card(_ runtime: SessionRuntime?, prompts: [String], density: SidebarDensity) -> Card? {
        guard density == .comfortable else { return nil }
        let state = state(of: runtime)
        var card = Card()
        if state == .needsYou { card.ask = runtime?.waitingAsk?.oneLine.nonEmpty }
        if state == .working, let plan = runtime?.planProgress { card.steps = plan.around }
        card.prompts = Array(prompts.prefix(card.ask != nil || !card.steps.isEmpty ? 2 : 3))
        return card.isEmpty ? nil : card
    }

    /// The first instruction on one line, when the title isn't it (the row's
    /// tooltip); nil otherwise.
    static func instruction(displayName: String, firstPrompt: String?) -> String? {
        guard let prompt = firstPrompt?.oneLine, !prompt.isEmpty, prompt != displayName.oneLine else { return nil }
        return prompt
    }
}

/// The mark on the sidebar's line beside a chat or one of its apps.
enum SidebarMark: Equatable, Sendable {
    /// Changed (a chat: finished) since you last went to it.
    case new
    /// What the agent is working on now.
    case working
    case needsYou, stopped

    var tone: SessionRowStatus.Tone {
        switch self {
        case .new: .fresh
        case .working: .working
        case .needsYou: .needsYou
        case .stopped: .error
        }
    }

    /// Said of a whole folder (its tab).
    var words: String {
        switch self {
        case .new: "Finished"
        case .working: "Working"
        case .needsYou: "Needs you"
        case .stopped: "Stopped"
        }
    }

    /// Whether something that changed at `changed` is news: it's after you were
    /// last there (never: since the window opened, `since`).
    static func isNew(changed: Date?, seen: Date?, since: Date) -> Bool {
        changed.map { $0 > max(seen ?? since, since) } ?? false
    }

    /// A folded name's: the chat's own, else what's most pressing inside.
    static func rolledUp(_ status: SessionRowStatus, apps: [SidebarMark]) -> SidebarMark? {
        if let own = status.mark(appInUse: false) { return own }
        return [.needsYou, .working, .new].first(where: apps.contains)
    }
}

/// A folder's mark on its window's tab: what's most pressing of its chats. One
/// waits for you, one is working, or one stopped or finished with you elsewhere
/// (in another tab, for the chat this tab is on).
struct FolderTabMark {
    private var busy: Set<UUID> = []
    /// How the busy ones ended while the tab was behind another.
    private var ended: [UUID: SidebarMark] = [:]

    /// The mark for the chats' `states` now. `asksYou`: something else of the
    /// folder's waits for you (its browser, its sandbox's network).
    mutating func update(_ states: [UUID: SessionRowStatus.State], asksYou: Bool, isBehind: Bool) -> SidebarMark? {
        let now = Set(states.filter { [.needsYou, .working].contains($0.value) }.keys)
        if isBehind {
            for id in busy.subtracting(now) {
                switch states[id] {
                case .stopped: ended[id] = .stopped
                case .finishedSeen, .finishedUnread: ended[id] = .new
                default: break   // closed
                }
            }
            ended = ended.filter { states[$0.key] != nil && !now.contains($0.key) }
        } else {
            ended = [:]   // you're looking at it
        }
        busy = now
        if asksYou || states.values.contains(.needsYou) { return .needsYou }
        if states.values.contains(.working) { return .working }
        if ended.values.contains(.stopped) { return .stopped }
        return ended.isEmpty && !states.values.contains(.finishedUnread) ? nil : .new
    }
}

/// `FolderTabMark` beside the folder's name in the tab: the sidebar's dot, or its spinner.
final class TabMarkView: NSView {
    private let dot = StatusDotView(), spinner = StatusSpinnerView()
    private static let side: CGFloat = 10

    init(_ mark: SidebarMark, dark: Bool) {
        super.init(frame: NSRect(x: 0, y: 0, width: Self.side, height: Self.side))
        let shown: NSView = mark == .working ? spinner : dot
        let color = SidebarPalette.color(for: mark.tone, dark: dark)
        (dot.color, spinner.color) = (color, color)
        shown.frame = bounds
        shown.autoresizingMask = [.width, .height]
        addSubview(shown)
        NSLayoutConstraint.activate([widthAnchor.constraint(equalToConstant: Self.side),
                                     heightAnchor.constraint(equalToConstant: Self.side)])
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(mark.words)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
}

/// What a waiting agent is waiting for, in the row's words: "permission to
/// run swift test", "a question".
enum WaitingFor {
    /// From a permission request's title (the tool call's: "`swift test`",
    /// "Edit `Sources/App.swift`", "Fetch https://…").
    static func permission(_ title: String) -> String {
        let line = title.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let plain = line.replacingOccurrences(of: "`", with: "").trimmingCharacters(in: .whitespaces)
        guard !plain.isEmpty, line != "Allow this action?" else { return "permission" }
        if line.hasPrefix("`") { return "permission to run \(plain)" }
        let first = plain.prefix { !$0.isWhitespace }
        // "Edit x" → "permission to edit x": a capitalized word is the tool's verb.
        if let initial = first.first, initial.isUppercase, first.dropFirst().allSatisfy(\.isLowercase), first.count > 1 {
            return "permission to \(first.lowercased())\(plain.dropFirst(first.count))"
        }
        return "permission for \(plain)"
    }

    /// A permission request as the sidebar card asks it: "Allow `swift test`?"
    /// ("Allow this action?" when it doesn't say).
    static func ask(permission title: String) -> String {
        let line = title.split(whereSeparator: \.isNewline).first.map(String.init)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        guard !line.isEmpty, line != "Allow this action?" else { return "Allow this action?" }
        return "Allow \(line)?"
    }

    /// From an agent's question: a sign-in link, one question, or several.
    static func question(_ q: AgentQuestion) -> String {
        if case .url = q.mode { return "a sign-in" }
        let n = q.questions.count
        return n > 1 ? "\(n) questions" : "a question"
    }
}

/// How much each of a sidebar's rows says (Folder Settings ▸ General: One Line / Compact
/// / Comfortable). One line: its name and its state's dot; the rest is in its
/// tooltip.
enum SidebarDensity: String, Codable, CaseIterable, Sendable {
    case oneLine, compact, comfortable

    /// (Not the key from before one line was the sidebar's design.)
    static let defaultsKey = "SidebarRowDensity"
    /// Posted (object nil) when it changes: every sidebar re-lays its rows.
    static let didChange = Notification.Name("SidebarDensityDidChange")

    /// For a folder that hasn't picked (`ThemeController.sidebarRows`).
    static var current: SidebarDensity {
        get { UserDefaults.standard.string(forKey: defaultsKey).flatMap(SidebarDensity.init(rawValue:)) ?? .oneLine }
        set {
            guard newValue != current else { return }
            UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey)
            NotificationCenter.default.post(name: didChange, object: nil)
        }
    }

    var title: String {
        switch self {
        case .oneLine: "One Line"
        case .compact: "Compact"
        case .comfortable: "Comfortable"
        }
    }

    /// A session row's height: two lines (54 / 40), plus the instruction line
    /// when it shows (comfortable only).
    /// A card's height: its two lines, then its detail's — a box for what
    /// it asks, a line for each step and each quote.
    func sessionRowHeight(card: SessionRowStatus.Card? = nil) -> CGFloat {
        switch self {
        case .comfortable:
            guard let card else { return 50 }
            let lines = CGFloat(card.steps.count + card.prompts.count)
            return 54 + (card.ask == nil ? 0 : 44) + lines * 16
        case .compact:
            return 40
        case .oneLine:
            return 32
        }
    }
}

/// Whether the sidebar's sessions move by themselves: whatever needs you
/// first, then what's working, then the last active. Off, they stay where you
/// have them, and drag.
enum SidebarSorting {
    static let defaultsKey = "SidebarSortsByActivity"
    /// Posted (object nil) when it changes: every sidebar lists its sessions again.
    static let didChange = Notification.Name("SidebarSortingDidChange")

    static var byActivity: Bool {
        get { UserDefaults.standard.bool(forKey: defaultsKey) }
        set {
            guard newValue != byActivity else { return }
            UserDefaults.standard.set(newValue, forKey: defaultsKey)
            NotificationCenter.default.post(name: didChange, object: nil)
        }
    }
}

/// The sidebar's colours, derived from its theme's background and foreground
/// so any sidebar (vivid, light) gets the same relationships. On the default
/// dark sidebar (#2A2320 / #F2EDE8) these come out at the design's values.
struct SidebarPalette {
    let isDark: Bool
    let background: NSColor
    let foreground: NSColor
    /// The title of a row that isn't live, unread or selected (#CFC5BC).
    let dimForeground: NSColor
    /// Details, the time, the chevron (#A89C92).
    let muted: NSColor
    /// The italic first instruction (#8E8278).
    let instruction: NSColor
    /// The search field's hint (#7F736A).
    let hint: NSColor
    /// The selected / focused-pane row, the + button (#3F3631).
    let selectedFill: NSColor
    /// A row open in another pane (#322B27).
    let otherPaneFill: NSColor
    /// Hover (#342C28).
    let hoverFill: NSColor
    /// The search field (#1F1A17).
    let searchFill: NSColor
    /// The rail child rows hang from (#4F443E).
    let rail: NSColor
    /// The footer's top border (#3A322D).
    let separator: NSColor

    init(background: NSColor, foreground: NSColor, isDark: Bool) {
        self.isDark = isDark
        self.background = background
        self.foreground = foreground
        func mix(_ t: CGFloat) -> NSColor { background.mixed(with: foreground, t) }
        dimForeground = mix(0.80)
        muted = mix(0.62)
        instruction = mix(0.47)
        hint = mix(0.40)
        selectedFill = mix(0.10)
        otherPaneFill = mix(0.045)
        hoverFill = mix(0.055)
        rail = mix(0.17)
        separator = mix(0.075)
        // A well below the sidebar on a dark one; a light tint on a light one.
        searchFill = isDark ? background.mixed(with: .black, 0.26) : mix(0.06)
    }

    /// The sidebar as part of the window's desk.
    init(_ desk: DeskColors) {
        func over(_ color: NSColor) -> NSColor { desk.side.mixed(with: color, 1) }
        isDark = desk.sidebarIsDark
        (background, foreground) = (desk.side, desk.ink)
        dimForeground = desk.side.mixed(with: desk.ink, 0.86)
        muted = desk.dim
        instruction = desk.faint
        hint = desk.faint
        selectedFill = over(desk.selected)
        otherPaneFill = over(desk.open)
        hoverFill = over(desk.open)
        searchFill = over(desk.field)
        rail = desk.side.mixed(with: desk.faint, 0.55)
        separator = desk.side.mixed(with: desk.ink, 0.075)
    }

    /// The fixed status colours (chosen to differ in lightness too), a
    /// little darker on a light sidebar so they read on it.
    func color(for tone: SessionRowStatus.Tone) -> NSColor {
        tone == .muted ? muted : Self.color(for: tone, dark: isDark)
    }
    static func color(for tone: SessionRowStatus.Tone, dark: Bool) -> NSColor {
        let base: NSColor = switch tone {
        case .needsYou: Self.needsYou
        case .working: .sessionWorking
        case .fresh: Self.fresh
        case .live: Self.live
        case .error, .muted: Self.error
        }
        return dark ? base : base.mixed(with: .black, 0.25)
    }

    func color(for tone: SessionRowStatus.TimeTone) -> NSColor {
        switch tone {
        case .status(let t): color(for: t)
        case .foreground: foreground
        case .muted: muted
        }
    }

    static let needsYou = NSColor.hex("F2B13A")
    static let fresh = NSColor.hex("7FB3FF")
    /// Running and ready: green, lighter than the error red, darker than the amber.
    static let live = NSColor.hex("5CC98B")
    static let error = NSColor.hex("FF6B6B")
}

extension NSColor {
    /// This colour `t` of the way to `other` (sRGB, opaque).
    func mixed(with other: NSColor, _ t: CGFloat) -> NSColor {
        guard let a = usingColorSpace(.sRGB), let b = other.usingColorSpace(.sRGB) else { return self }
        // A translucent foreground (e.g. white at 6 %) mixes as what it looks like over this.
        let bA = b.alphaComponent
        func channel(_ x: CGFloat, _ y: CGFloat) -> CGFloat { x + ((y * bA + x * (1 - bA)) - x) * t }
        return NSColor(srgbRed: channel(a.redComponent, b.redComponent), green: channel(a.greenComponent, b.greenComponent),
                       blue: channel(a.blueComponent, b.blueComponent), alpha: 1)
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

// MARK: - The slim rail (the sidebar hidden)

/// What the sidebar leaves behind when it's hidden: the project, and each
/// session as its icon over a time — no words — so a window still says which
/// project it is, and which of its sessions work or wait for you. The open
/// session's children (its canvas, forks, subagents, workflows) get a second
/// column. Design: .sandshell/canvas/sidebar-hidden, R. Pure: `RailModel`
/// fills it in, `RailView` draws it.
struct SidebarRail: Equatable {
    typealias State = SessionRowStatus.State

    static let width: CGFloat = AccountRail.width
    static let childrenWidth: CGFloat = 92

    /// What an icon says about the session's children while they aren't shown
    /// beside it: the most urgent of them.
    enum ChildMark: Equatable { case none, some, working, needsYou }

    struct Item: Equatable, Identifiable {
        let id: UUID
        let name: String
        let agent: AgentKind
        let tint: DesignColor?
        var icon: SessionIcon?
        let state: State
        let time: String?
        /// "Needs you · permission to run tests", for its card and VoiceOver.
        let status: String
        /// What it asks, whole, while it waits.
        let ask: String?
        let children: ChildMark
        let isOpen: Bool
    }

    struct Child: Equatable, Identifiable {
        enum Kind: Equatable { case canvas(DesignColor), browser(DesignColor), fork(AgentKind), subagent, workflow }
        enum ID: Hashable { case canvas(UUID, CanvasRef), browser(UUID, UUID), fork(UUID), subagent(UUID, String), workflow(UUID, String) }
        let id: ID
        let kind: Kind
        let name: String
        let state: State
        let time: String?
        var isOpen = false

        var kindTitle: String {
            switch kind {
            case .canvas: "Canvas"
            case .browser: "Browser"
            case .fork: "Fork"
            case .subagent: "Subagent"
            case .workflow: "Workflow"
            }
        }
    }

    var items: [Item] = []
    /// The open session's, in the second column (none: no column).
    var children: [Child] = []

    /// How wide it is now.
    var width: CGFloat { Self.width + (children.isEmpty ? 0 : Self.childrenWidth) }

    // MARK: Times

    /// The time under an icon. With a colon it's counting now: how long it has
    /// worked, or how long it has waited for you. "3m" is how long ago it was active.
    static func time(_ runtime: SessionRuntime?, lastActivity: Date?, now: Date = .now) -> String? {
        if SessionRowStatus.state(of: runtime) == .needsYou, let since = runtime?.lastActivityAt {
            return SessionRowStatus.elapsed(now.timeIntervalSince(since))
        }
        return SessionRowStatus.time(runtime, lastActivity: lastActivity, now: now)
    }

    // MARK: Children

    /// A session's canvases, the last changed first: as many as the sidebar
    /// lists before "Show more", and any that's open beside it or being drawn.
    static func canvases(of session: UUID, _ canvases: [CanvasSummary], open: [CanvasRef], drawing: Set<CanvasRef>,
                         tint: DesignColor, now: Date = .now) -> [Child] {
        canvases.enumerated().compactMap { i, canvas in
            let isOpen = open.contains { $0.matches(canvas.ref) }, isDrawn = drawing.contains(canvas.ref)
            guard i < SidebarListController.canvasesListed || isOpen || isDrawn else { return nil }
            return Child(id: .canvas(session, canvas.ref), kind: .canvas(tint), name: canvas.title,
                         state: isDrawn ? .working : .finishedSeen,
                         time: isDrawn ? "now" : canvas.updated.map { SessionRowStatus.ago($0, now: now) }, isOpen: isOpen)
        }
    }

    /// A session's browsers, in its rows' order: one an agent is using is working.
    static func browsers(of session: UUID, _ browsers: [BrowserSummary], open: [CanvasRef], tint: DesignColor, now: Date = .now) -> [Child] {
        browsers.map { browser in
            Child(id: .browser(session, browser.id), kind: .browser(tint), name: browser.title,
                  state: browser.isAsking ? .needsYou : browser.isWorking ? .working : .finishedSeen,
                  time: browser.isWorking || browser.isAsking ? "now" : SessionRowStatus.ago(browser.usedAt, now: now),
                  isOpen: open.contains(browser.ref))
        }
    }

    /// A finished subagent or workflow stays this long (its time says when it
    /// finished), so the column doesn't come and go with each one.
    static let finishedStays: TimeInterval = 600

    /// A session's subagents and workflows, oldest first: the running ones, and
    /// those that ended a short while ago.
    static func agents(of session: UUID, subagents: [SubagentInfo], workflows: [WorkflowRun], tasks: [BackgroundTask],
                       now: Date = .now) -> [Child] {
        func recent(_ date: Date?) -> Bool { date.map { now.timeIntervalSince($0) < finishedStays } ?? false }
        func time(running: Bool, start: Date?, end: Date?) -> String? {
            running ? start.map { SessionRowStatus.elapsed(now.timeIntervalSince($0)) } : end.map { SessionRowStatus.ago($0, now: now) }
        }
        let subs = subagents.filter { $0.isRunning || recent($0.lastWrite) }.map { info in
            (info.startedAt, Child(id: .subagent(session, info.id), kind: .subagent, name: info.title, state: state(info.state),
                                   time: time(running: info.isRunning, start: info.startedAt, end: info.lastWrite)))
        }
        let runs = workflows.compactMap { run -> (Date, Child)? in
            let running = isRunning(run, tasks: tasks)
            guard running || recent(run.lastWrite) else { return nil }
            let failed = run.agents.contains { $0.state == .failed }
            return (run.startedAt ?? .distantPast,
                    Child(id: .workflow(session, run.id), kind: .workflow, name: run.name,
                          state: running ? .working : failed ? .stopped : .finishedSeen,
                          time: time(running: running, start: run.startedAt, end: run.lastWrite)))
        }
        return (subs + runs).sorted { $0.0 < $1.0 }.map(\.1)
    }

    private static func state(_ state: SubagentInfo.State) -> State {
        switch state {
        case .running: .working
        case .failed: .stopped
        case .done, .stopped: .finishedSeen
        }
    }

    static func isRunning(_ run: WorkflowRun, tasks: [BackgroundTask]) -> Bool {
        tasks.first { $0.runID == run.id }.map(\.isRunning) ?? !run.agentsSettled
    }

    /// The most urgent of a session's children, for its icon.
    static func mark(_ states: [State]) -> ChildMark {
        if states.contains(.needsYou) { return .needsYou }
        if states.contains(.working) { return .working }
        return states.isEmpty ? .none : .some
    }

    /// The session whose family the second column shows: the open one, or the
    /// source an open fork is listed under.
    static func family(of open: UUID?, in order: [SessionOrder.Entry]) -> UUID? {
        guard let open, let entry = order.first(where: { $0.id == open }) else { return nil }
        return entry.nestedUnder ?? entry.id
    }

    // MARK: On or off

    static let defaultsKey = "SidebarRailWhenHidden"
    /// Posted (object nil) when it changes: every window shows or drops its rail.
    static let didChange = Notification.Name("SidebarRailDidChange")

    /// Settings ▸ Appearance ▸ Sidebar (on unless turned off).
    static var isOn: Bool {
        get { UserDefaults.standard.object(forKey: defaultsKey) as? Bool ?? true }
        set {
            guard newValue != isOn else { return }
            UserDefaults.standard.set(newValue, forKey: defaultsKey)
            NotificationCenter.default.post(name: didChange, object: nil)
        }
    }
}

/// Keeps a window's rail current while it shows (and does nothing while it doesn't).
@MainActor
final class RailModel: ObservableObject {
    @Published fileprivate(set) var rail = SidebarRail()
    @Published fileprivate(set) var profile: RootProfile
    @Published fileprivate(set) var desk: DeskColors
    /// The traffic lights are in the tabs' row, not over the rail.
    @Published var isUnderTabRow = false

    /// The rail shows: it follows the workspace, and its times tick.
    var isActive = false {
        didSet {
            guard isActive != oldValue else { return }
            if isActive { start() } else { cancellables.removeAll(); card.hide() }
        }
    }

    /// Its width changed (the second column came or went).
    var onWidthChange: (() -> Void)?
    var onShowSidebar: (() -> Void)?
    var onToggleApps: ((UUID) -> Void)?
    /// A canvas beside its chat: the only one (`alone`), or with the ones open.
    var onShowCanvas: ((CanvasRef, UUID, _ alone: Bool) -> Void)?
    /// An app's tile clicked: it comes up, or takes the focus if it's there.
    var onPickApp: ((CanvasRef, UUID, _ alone: Bool) -> Void)?
    var newSessionMenu: (() -> NSMenu?)?
    let card = RailCardPanel()

    let controller: WorkspaceController
    private var cancellables: Set<AnyCancellable> = []
    private var refreshQueued = false

    init(controller: WorkspaceController) {
        self.controller = controller
        profile = controller.rootProfile
        desk = controller.desk
    }

    private func start() {
        let changes: [AnyPublisher<Void, Never>] = [
            controller.$revision.map { _ in () }.eraseToAnyPublisher(),
            controller.$selection.map { _ in () }.eraseToAnyPublisher(),
            controller.$runtimes.map { _ in () }.eraseToAnyPublisher(),
            controller.$subagents.map { _ in () }.eraseToAnyPublisher(),
            controller.$workflows.map { _ in () }.eraseToAnyPublisher(),
            controller.$canvases.map { _ in () }.eraseToAnyPublisher(),
            controller.$drawingCanvases.map { _ in () }.eraseToAnyPublisher(),
            controller.$browsers.map { _ in () }.eraseToAnyPublisher(),
            controller.$rootProfile.map { _ in () }.eraseToAnyPublisher(),
            controller.theme.$colors.map { _ in () }.eraseToAnyPublisher(),
            controller.clockTick.map { _ in () }.eraseToAnyPublisher(),
        ]
        Publishers.MergeMany(changes).sink { [weak self] in self?.refreshSoon() }.store(in: &cancellables)
        refresh()
    }

    /// One refresh for however many of them change together.
    private func refreshSoon() {
        guard !refreshQueued else { return }
        refreshQueued = true
        DispatchQueue.main.async { [weak self] in
            self?.refreshQueued = false
            self?.refresh()
        }
    }

    private func refresh() {
        guard isActive else { return }
        if profile != controller.rootProfile { profile = controller.rootProfile }
        if desk != controller.desk { desk = controller.desk }
        let next = make(now: .now)
        guard next != rail else { return }
        let width = rail.width
        rail = next
        if next.width != width { onWidthChange?() }
    }

    private func make(now: Date) -> SidebarRail {
        let order = controller.sessionOrder
        let open: UUID? = if case .session(let id)? = controller.selection { id } else { nil }
        let family = SidebarRail.family(of: open, in: order)
        var rail = SidebarRail()
        for entry in order where entry.nestedUnder == nil {
            guard let session = controller.session(id: entry.id) else { continue }
            let runtime = controller.runtime(entry.id)
            let status = SessionRowStatus.of(runtime, agent: session.agent)
            let children = children(of: session, forks: order.filter { $0.nestedUnder == entry.id }.map(\.id), open: open, now: now)
            if entry.id == family { rail.children = children }
            rail.items.append(.init(
                id: entry.id, name: controller.displayName(of: session), agent: session.agent, tint: session.badgeTint,
                icon: session.icon,
                state: status.state,
                time: SidebarRail.time(runtime, lastActivity: controller.lastActivity(entry.id), now: now),
                status: [status.word, status.detail].compactMap { $0 }.joined(separator: " · "),
                ask: status.state == .needsYou ? runtime?.waitingAsk?.oneLine.nonEmpty : nil,
                // The second column shows the open session's children themselves.
                children: entry.id == family ? .none : SidebarRail.mark(children.map(\.state)),
                isOpen: entry.id == open))
        }
        return rail
    }

    private func children(of session: Session, forks: [UUID], open: UUID?, now: Date) -> [SidebarRail.Child] {
        // An open fork's own, with its source's.
        let owners = [session.id] + forks.filter { $0 == open }
        var children = owners.flatMap { canvases(of: $0, isOpen: $0 == open, now: now) + browsers(of: $0, isOpen: $0 == open, now: now) }
        children += forks.compactMap { id in
            guard let fork = controller.session(id: id) else { return nil }
            let runtime = controller.runtime(id)
            return .init(id: .fork(id), kind: .fork(fork.agent), name: controller.displayName(of: fork),
                         state: SessionRowStatus.state(of: runtime),
                         time: SidebarRail.time(runtime, lastActivity: controller.lastActivity(id), now: now), isOpen: id == open)
        }
        for owner in owners {
            children += SidebarRail.agents(of: owner, subagents: controller.subagents[owner] ?? [],
                                           workflows: controller.workflows[owner] ?? [], tasks: controller.backgroundTasks[owner] ?? [],
                                           now: now)
        }
        return children
    }

    private func canvases(of id: UUID, isOpen: Bool, now: Date) -> [SidebarRail.Child] {
        guard let session = controller.session(id: id), let tint = session.designTint else { return [] }
        let listed = controller.canvasList(of: session)
        // A new board has no page to list yet: the board itself.
        guard !listed.isEmpty else {
            guard let board = session.board, controller.boardFolder(of: session) != nil else { return [] }
            return [.init(id: .canvas(id, CanvasRef(board: board)), kind: .canvas(tint), name: "Canvas", state: .idle, time: nil,
                          isOpen: isOpen && !session.boardHidden)]
        }
        return SidebarRail.canvases(of: id, listed, open: isOpen ? controller.shownCanvases(of: id) : [],
                                    drawing: controller.drawingCanvases, tint: tint, now: now)
    }

    private func browsers(of id: UUID, isOpen: Bool, now: Date) -> [SidebarRail.Child] {
        guard let browsers = controller.browsers[id], let tint = controller.session(id: id).flatMap(controller.pairTint) else { return [] }
        return SidebarRail.browsers(of: id, browsers, open: isOpen ? controller.shownCanvases(of: id) : [], tint: tint, now: now)
    }

    // MARK: Clicks

    func open(_ id: UUID) {
        card.hide()
        controller.selection = .session(id)
    }

    func open(_ child: SidebarRail.Child) {
        card.hide()
        switch child.id {
        // As its sidebar row does: beside the ones open, or with ⌥ it alone.
        case .canvas(let id, let canvas): onPickApp?(canvas, id, NSEvent.modifierFlags.contains(.option))
        case .browser(let id, let browser): onPickApp?(CanvasRef(browser: browser), id, NSEvent.modifierFlags.contains(.option))
        case .fork(let id): controller.selection = .session(id)
        case .subagent(let session, let id):
            guard let info = controller.subagents[session]?.first(where: { $0.id == id }) else { return }
            SubagentWindowController.show(info, workspace: controller)
        case .workflow(let session, let id):
            guard let run = controller.workflows[session]?.first(where: { $0.id == id }) else { return }
            WorkflowWindowController.show(run, sessionID: session, workspace: controller, stop: nil)
        }
    }

    func popNewSessionMenu() {
        card.hide()
        newSessionMenu?()?.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }
}

/// The rail, in the sidebar's color.
struct RailView: View {
    @ObservedObject var model: RailModel

    /// The window's colors: the account rail's, then the desk's beside it.
    private var desk: DeskColors { model.desk }
    private var background: NSColor { desk.rail }
    private var ink: NSColor { desk.ink }
    private var childrenBackground: NSColor { desk.side }

    var body: some View {
        HStack(spacing: 0) {
            sessions
                .frame(width: SidebarRail.width)
                .background(Color(nsColor: background))
            if !model.rail.children.isEmpty {
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 6) {
                        ForEach(model.rail.children) { RailChildTile(child: $0, model: model) }
                    }
                    .padding(.horizontal, 7)
                    .padding(.top, 12)
                }
                .frame(width: SidebarRail.childrenWidth)
                .background(Color(nsColor: childrenBackground))
            }
        }
        .foregroundStyle(Color(nsColor: ink))
        .ignoresSafeArea()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Sessions")
    }

    private var sessions: some View {
        VStack(spacing: 0) {
            // The traffic lights' band.
            Color.clear.frame(height: model.isUnderTabRow ? 10 : 42)
            Button { model.card.hide(); model.onShowSidebar?() } label: {
                VStack(spacing: 4) {
                    Image(systemName: model.profile.icon)
                        .font(.role(.title))
                        .frame(width: 32, height: 32)
                        .background(Color(nsColor: ink).opacity(0.18), in: .rect(cornerRadius: 9))
                    Text(model.controller.workspace.rootURL.lastPathComponent)
                        .font(.role(.meta)).fontWeight(.semibold)
                        .lineLimit(1).truncationMode(.middle)
                }
                .frame(maxWidth: .infinity)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help("\(model.controller.workspace.rootURL.path(percentEncoded: false).tildeAbbreviated): show the sidebar (⌃⌘S)")
            .accessibilityIdentifier("rail-folder")
            .padding(.bottom, 8)
            ScrollView(showsIndicators: false) {
                VStack(spacing: 4) {
                    ForEach(model.rail.items) { RailSessionTile(item: $0, model: model) }
                }
            }
            Button("New Session", systemImage: "plus") { model.popNewSessionMenu() }
                .labelStyle(.iconOnly)
                .font(.role(.title))
                .buttonStyle(.plain)
                .frame(width: 32, height: 32)
                .contentShape(.rect)
                .help("New Session")
                .accessibilityIdentifier("rail-new-session")
                .padding(.vertical, 6)
        }
        .padding(.horizontal, 6)
    }
}

/// A session: its icon, ringed while it works, over its time.
private struct RailSessionTile: View {
    let item: SidebarRail.Item
    let model: RailModel

    var body: some View {
        Button { model.open(item.id) } label: {
            VStack(spacing: 2) {
                ZStack {
                    if item.state == .working { RailSpinner().frame(width: 32, height: 32) }
                    badge.opacity(item.state == .idle ? 0.7 : 1)
                }
                .frame(width: 32, height: 32)
                .overlay(alignment: .topTrailing) { RailMark(state: item.state) }
                RailTime(time: item.time, state: item.state)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 5)
            .padding(.bottom, 4)
            .overlay(alignment: .trailing) { childMark.padding(.trailing, 2) }
        }
        .buttonStyle(RailTileStyle(state: item.state, isOpen: item.isOpen))
        .contextMenu {
            if let title = model.controller.appsTitle(of: item.id) { Button(title) { model.onToggleApps?(item.id) } }
            Button("Close Session") { model.controller.closeSession(item.id) }
        }
        .railCard(model.card, title: item.name, status: item.status, state: item.state, ask: item.ask)
        .accessibilityLabel([item.name, item.agent.displayName, item.status, item.time].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(item.isOpen ? .isSelected : [])
        .accessibilityIdentifier("rail-session")
    }

    private var badge: some View {
        BadgeMark(color: item.tint?.color ?? item.agent.badgeColor,
                  content: item.agent.badgeContent(item.icon), side: 22)
    }

    /// Children it has out of sight; amber when one needs you.
    @ViewBuilder private var childMark: some View {
        switch item.children {
        case .none: EmptyView()
        case .some: Image(systemName: "chevron.right").font(.mark(8, weight: .bold)).opacity(0.7)
        case .working: RailSpinner().frame(width: 9, height: 9)
        case .needsYou: Circle().fill(Color(nsColor: SidebarPalette.needsYou)).frame(width: 9, height: 9)
        }
    }
}

/// One of the open session's children: a canvas as a small page in its color.
private struct RailChildTile: View {
    let child: SidebarRail.Child
    let model: RailModel

    var body: some View {
        Button { model.open(child) } label: {
            VStack(spacing: 4) {
                glyph
                HStack(spacing: 4) {
                    if child.state == .working { RailSpinner().frame(width: 9, height: 9) }
                    if child.state == .finishedUnread || child.state == .stopped { RailMark(state: child.state) }
                    RailTime(time: child.time, state: child.state)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
        }
        .buttonStyle(RailTileStyle(state: child.state, isOpen: child.isOpen))
        .contextMenu {
            if case .canvas(let id, let canvas) = child.id {
                Button("Show Only This Canvas") { model.onShowCanvas?(canvas, id, true) }
                if child.isOpen {
                    Button("Close") { model.controller.closeCanvas(canvas, in: id) }
                } else {
                    Button("Show Beside the Others") { model.onShowCanvas?(canvas, id, false) }
                }
            }
            if case .browser(let id, let browser) = child.id {
                Button("Show Only This Browser") { model.onShowCanvas?(CanvasRef(browser: browser), id, true) }
                if child.isOpen {
                    Button("Hide") { model.controller.closeCanvas(CanvasRef(browser: browser), in: id) }
                } else {
                    Button("Show Beside the Others") { model.onShowCanvas?(CanvasRef(browser: browser), id, false) }
                }
                Divider()
                Button("Close Browser") { BrowserHub.hub(for: model.controller.rootURL).close(browser) }
            }
        }
        .railCard(model.card, title: child.name, status: child.kindTitle, state: child.state, ask: nil)
        .accessibilityLabel([child.name, child.kindTitle, child.time].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(child.isOpen ? .isSelected : [])
        .accessibilityIdentifier("rail-child")
    }

    @ViewBuilder private var glyph: some View {
        switch child.kind {
        case .canvas(let tint): RailPage(color: Color(nsColor: tint.color))
        case .browser(let tint): RailBrowser(color: Color(nsColor: tint.color))
        case .fork(let agent):
            BadgeMark(color: agent.badgeColor, content: agent.badgeContent, side: 22)
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: "arrow.triangle.branch").font(.mark(10, weight: .bold)).offset(x: 9, y: 2)
                }
        case .subagent:
            Circle().fill(Color(nsColor: AgentKind.claude.badgeColor)).frame(width: 22, height: 22)
                .overlay { Image(systemName: "sparkles").font(.mark(10, weight: .semibold)).foregroundStyle(.white) }
        case .workflow:
            Image(systemName: "point.3.connected.trianglepath.dotted").font(.mark(16, weight: .semibold)).frame(height: 22)
        }
    }
}

/// A canvas's mark: a page with its color down the side.
private struct RailPage: View {
    let color: Color

    var body: some View {
        HStack(spacing: 6) {
            color.frame(width: 16)
            VStack(alignment: .leading, spacing: 5) {
                line(22, 0.55)
                line(30, 0.22)
                line(26, 0.22)
            }
            Spacer(minLength: 0)
        }
        .frame(width: 62, height: 42)
        .background(.white)
        .clipShape(.rect(cornerRadius: 5))
        .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(.black.opacity(0.25), lineWidth: 0.5) }
    }

    private func line(_ width: CGFloat, _ strength: Double) -> some View {
        Capsule().fill(.black.opacity(strength)).frame(width: width, height: 4)
    }
}

/// A browser's mark: a page under its address bar, in its color.
private struct RailBrowser: View {
    let color: Color

    var body: some View {
        VStack(spacing: 0) {
            Capsule().fill(.white.opacity(0.9)).frame(height: 5).padding(.horizontal, 8)
                .frame(maxWidth: .infinity).frame(height: 13)
                .background(color)
            Image(systemName: "globe").font(.mark(15)).foregroundStyle(.black.opacity(0.45))
                .frame(maxHeight: .infinity)
        }
        .frame(width: 62, height: 42)
        .background(.white)
        .clipShape(.rect(cornerRadius: 5))
        .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(.black.opacity(0.25), lineWidth: 0.5) }
    }
}

/// The time under a tile, its digits steady as it counts.
private struct RailTime: View {
    let time: String?
    let state: SidebarRail.State

    var body: some View {
        Text(time ?? " ")
            .font(.role(.meta).monospacedDigit())
            .fontWeight(isBusy ? .semibold : .regular)
            .opacity(isBusy ? 1 : 0.85)
            .lineLimit(1)
            .fixedSize()
    }

    private var isBusy: Bool { [.needsYou, .working, .finishedUnread].contains(state) }
}

/// What a session's state adds to its icon's corner. Each differs in shape or
/// place, not only in color.
private struct RailMark: View {
    let state: SidebarRail.State

    var body: some View {
        switch state {
        case .needsYou:
            Image(systemName: "questionmark.circle.fill")
                .font(.mark(14, weight: .bold))
                .foregroundStyle(Color(nsColor: SidebarPalette.needsYou), Color(nsColor: RailTileStyle.needsYouInk))
                .offset(x: 3, y: -2)
        case .finishedUnread: dot(SidebarPalette.fresh)
        case .stopped: dot(SidebarPalette.error)
        case .working, .finishedSeen, .ready, .idle: EmptyView()
        }
    }

    private func dot(_ color: NSColor) -> some View {
        Circle().fill(Color(nsColor: color)).frame(width: 8, height: 8)
            .overlay { Circle().stroke(.black.opacity(0.35), lineWidth: 1.5) }
    }
}

/// A tile's fill: amber while it needs you, lighter while it's open or pointed at.
private struct RailTileStyle: ButtonStyle {
    /// Dark on the amber tile, whatever the sidebar's color.
    static let needsYouInk = NSColor.hex("221703")

    let state: SidebarRail.State
    let isOpen: Bool

    func makeBody(configuration: Configuration) -> some View { Tile(style: self, configuration: configuration) }

    private struct Tile: View {
        let style: RailTileStyle
        let configuration: Configuration
        @Environment(\.railInk) private var railInk
        @State private var isHovered = false

        var body: some View {
            let amber = style.state == .needsYou
            // Named, not `.foreground`: a button's label takes the system's, which
            // is white on a sidebar that needs dark text.
            let ink = Color(nsColor: railInk)
            configuration.label
                .environment(\.railInk, amber ? RailTileStyle.needsYouInk : railInk)
                .foregroundStyle(amber ? Color(nsColor: RailTileStyle.needsYouInk) : ink)
                .background {
                    if amber { RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: SidebarPalette.needsYou)) }
                }
                .background(ink.opacity(style.isOpen ? 0.18 : isHovered || configuration.isPressed ? 0.09 : 0),
                            in: .rect(cornerRadius: 8))
                .overlay {
                    // The open one, when its fill is already amber.
                    if amber, style.isOpen { RoundedRectangle(cornerRadius: 8).strokeBorder(ink, lineWidth: 2) }
                }
                .contentShape(.rect)
                .onHover { isHovered = $0 }
        }
    }
}

/// The sidebar's spinner, in the rail's ink (orange fades into a red or brown sidebar).
private struct RailSpinner: NSViewRepresentable {
    @Environment(\.railInk) private var ink

    func makeNSView(context: Context) -> StatusSpinnerView { StatusSpinnerView(frame: .zero) }
    func updateNSView(_ view: StatusSpinnerView, context: Context) { if view.color != ink { view.color = ink } }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: StatusSpinnerView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 10, height: 10))
    }
}

extension EnvironmentValues {
    /// The rail's text color, for what's drawn in AppKit.
    @Entry var railInk: NSColor = .white
}

// MARK: The card beside a tile you point at

extension View {
    /// Its whole name, its status and what it asks, beside the tile while the pointer is on it.
    fileprivate func railCard(_ panel: RailCardPanel, title: String, status: String, state: SidebarRail.State, ask: String?) -> some View {
        modifier(RailCardModifier(panel: panel, card: RailCard(title: title, status: status, needsYou: state == .needsYou, ask: ask)))
    }
}

private struct RailCardModifier: ViewModifier {
    let panel: RailCardPanel
    let card: RailCard
    @State private var frame = CGRect.zero

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame = $0 }
            .onHover { inside in if inside { panel.show(card, beside: frame) } else { panel.hide(card) } }
    }
}

struct RailCard: View, Equatable {
    let title: String
    let status: String
    let needsYou: Bool
    let ask: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.role(.title)).lineLimit(2)
            Text(status).font(.role(.meta))
                .foregroundStyle(needsYou ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                .lineLimit(2)
            if let ask { Text(ask).font(.role(.code)).lineLimit(4).padding(.top, 4) }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: 280, alignment: .leading)
        .padding(.horizontal, 13)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: .rect(cornerRadius: 9))
        .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(.separator) }
    }
}

/// One small window for the cards: it never takes the pointer or the focus.
@MainActor
final class RailCardPanel {
    /// The rail's view: where a tile's frame is measured from.
    weak var host: NSView?
    private var panel: NSPanel?
    private var shown: RailCard?
    private var pending: Task<Void, Never>?

    func show(_ card: RailCard, beside frame: CGRect) {
        pending?.cancel()
        shown = card
        // At once when moving from tile to tile, after a moment the first time.
        let delay = panel?.isVisible == true ? 0 : 250
        pending = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(delay))
            guard !Task.isCancelled else { return }
            self?.present(card, beside: frame)
        }
    }

    /// The pointer left `card`'s tile (and isn't on another's).
    func hide(_ card: RailCard) { if shown == card { hide() } }

    func hide() {
        pending?.cancel()
        shown = nil
        panel?.orderOut(nil)
    }

    private func present(_ card: RailCard, beside frame: CGRect) {
        guard let host, let window = host.window, window.isVisible else { return }
        let panel = self.panel ?? make()
        self.panel = panel
        let content = NSHostingView(rootView: card)
        panel.contentView = content
        let size = content.fittingSize
        let local = host.isFlipped ? frame : CGRect(x: frame.minX, y: host.bounds.height - frame.maxY, width: frame.width, height: frame.height)
        let tile = window.convertToScreen(host.convert(local, to: nil))
        let edge = window.convertToScreen(host.convert(host.bounds, to: nil)).maxX
        var origin = NSPoint(x: edge + 8, y: tile.maxY - size.height)
        if let screen = window.screen?.visibleFrame {
            origin.x = min(origin.x, screen.maxX - size.width)
            origin.y = max(origin.y, screen.minY)
        }
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        panel.appearanceSource = window
        if panel.parent !== window { panel.parent?.removeChildWindow(panel); window.addChildWindow(panel, ordered: .above) }
        panel.orderFront(nil)
    }

    private func make() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = true
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        return panel
    }
}

/// The detail area with the rail at its leading edge, while the sidebar is
/// hidden. Around the panes rather than a split item of its own: the saved
/// split (sidebar, panes, Files) stays the same.
@MainActor
final class RailHostController: NSViewController {
    let model: RailModel
    private let content: NSViewController
    private var host: NSHostingView<AnyView>?
    private var railWidth: NSLayoutConstraint?

    /// The room it takes changed (0: not shown).
    var onWidthChange: ((CGFloat) -> Void)?

    init(model: RailModel, content: NSViewController) {
        self.model = model
        self.content = content
        super.init(nibName: nil, bundle: nil)
        model.onWidthChange = { [weak self] in self?.updateWidth() }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    var isShown = false {
        didSet {
            guard isShown != oldValue else { return }
            model.isActive = isShown
            updateWidth()
        }
    }

    private(set) var width: CGFloat = 0

    private func updateWidth() {
        let width = isShown ? model.rail.width : 0
        host?.isHidden = !isShown
        railWidth?.constant = width
        guard width != self.width else { return }
        self.width = width
        onWidthChange?(width)
    }

    override func loadView() {
        let view = NSView()
        let host = NSHostingView(rootView: AnyView(RailRoot(model: model)))
        host.sizingOptions = []
        host.safeAreaRegions = []
        host.isHidden = true
        addChild(content)
        for v in [host, content.view] {
            v.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(v)
        }
        let railWidth = host.widthAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            railWidth,
            host.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.topAnchor.constraint(equalTo: view.topAnchor),
            host.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            content.view.leadingAnchor.constraint(equalTo: host.trailingAnchor),
            content.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            content.view.topAnchor.constraint(equalTo: view.topAnchor),
            content.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        self.host = host
        self.railWidth = railWidth
        model.card.host = host
        self.view = view
        updateWidth()
    }
}

/// The rail with its ink in the environment (its spinners are AppKit's).
private struct RailRoot: View {
    @ObservedObject var model: RailModel
    var body: some View {
        RailView(model: model)
            .environment(\.railInk, model.desk.ink)
            .environment(\.colorScheme, model.desk.sidebarIsDark ? .dark : .light)
    }
}
