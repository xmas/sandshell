import AppKit
import SwiftUI

/// What a card's title bar of a given width spells out: its name always, the
/// branch chip beside it from 360 pt, Chat | Terminal from 560
/// (narrower they're in ⋯ only, as they always are too). Widths are the strip's own.
struct PaneStripCondensing: Equatable, Sendable {
    /// The branch chip shows, and where it runs is spelled out.
    var branch = true
    /// Chat | Terminal is on the bar.
    var switches = true

    static let branchBelow: CGFloat = 360
    static let switchesBelow: CGFloat = 560

    init(branch: Bool = true, switches: Bool = true) {
        self.branch = branch
        self.switches = switches
    }

    init(width: CGFloat) { self.init(branch: width >= Self.branchBelow, switches: width >= Self.switchesBelow) }
}

/// How a pane shows its session, for the strip's two-segment switch.
enum PaneViewMode: Equatable, Sendable {
    case chat, terminal

    /// The switch for `session`: its current view, or nil when it has none —
    /// an agent that can't chat (no ACP), or a terminal-only session (an agent
    /// run in another agent's sandbox).
    static func current(for session: Session) -> PaneViewMode? {
        guard SbxCommand.supportsACP(session.agent), session.containerAgent == nil else { return nil }
        return session.isChat ? .chat : .terminal
    }
}

/// The strip's colours, from the terminal's: the strip is the top of the
/// terminal's frame, and a terminal can be dark in a light app. The default
/// light theme lands near the design's #F0EAE3 fill, #5C524B crumbs and
/// #BDB2A8 separators; a dark terminal gets the same steps toward its text.
extension ThemeColors {
    fileprivate var termIsDark: Bool {
        guard let c = termBg.usingColorSpace(.sRGB) else { return isDark }
        return 0.2126 * c.redComponent + 0.7152 * c.greenComponent + 0.0722 * c.blueComponent < 0.5
    }
    fileprivate func termMix(_ fraction: CGFloat) -> NSColor {
        termBg.blended(withFraction: fraction, of: termText) ?? termText
    }
    /// A card's title bar, a step off its content.
    var stripFill: NSColor { termMix(termIsDark ? 0.06 : 0.04) }
    var stripCrumb: NSColor { termMix(0.7) }
    var stripName: NSColor { termText }
    var stripHover: NSColor { termText.withAlphaComponent(0.07) }
    /// The view switch's track and its selected segment.
    var stripTrack: NSColor { termText.withAlphaComponent(termIsDark ? 0.1 : 0.07) }
    var stripSegment: NSColor { termIsDark ? NSColor.white.withAlphaComponent(0.16) : .white }
    var stripSegmentShadow: NSColor { NSColor.black.withAlphaComponent(termIsDark ? 0.35 : 0.1) }
}

/// A card's title bar, and the window's: one 36 pt line that never wraps.
/// A session's: its agent's badge, its name and the branch (which gives way
/// first), then where it runs, Chat | Terminal while there's room,
/// Remote Control's antenna while it's on, ⋯ (everything else) and, with
/// something to keep, ✕. An app's beside its chat (a canvas, a browser): what
/// it is, who's using it — then the bar takes the sidebar's hue (`DeskColors`)
/// — ⋯, a canvas's full screen, and ✕, which hides it.
@MainActor
final class PaneStripView: NSView {
    static let height: CGFloat = 36
    /// Room for the traffic lights, for a card at the window's top-left
    /// with neither the sidebar nor the rail beside it.
    static let trafficLightsWidth: CGFloat = 62
    private static let sidePadding: CGFloat = 10
    private static let controlSize: CGFloat = 24
    private static let controlGap: CGFloat = 2
    /// Between the crumbs and the controls.
    private static let crumbsGap: CGFloat = 8
    /// Between the name and the branch chip.
    private static let chipGap: CGFloat = 6
    /// The name never gets narrower.
    static let nameMinWidth: CGFloat = 72
    /// The controls' symbols (larger than meta's: they're the strip's targets).
    private static let controlSymbol: CGFloat = 14

    // Actions (the pane's).
    var onShowFiles: ((_ changesOnly: Bool) -> Void)?
    var onPickView: ((PaneViewMode) -> Void)?
    var onSplitRight: (() -> Void)?
    var onSplitDown: (() -> Void)?
    var onClose: (() -> Void)?
    /// The session's own controls: stop its process, start it again.
    var onStopSession: (() -> Void)?
    var onRestartSession: (() -> Void)?
    /// Remote Control (its popover goes below the view passed).
    var onRemote: ((NSView) -> Void)?
    /// "Continue on This Mac…" and the like: the sections the session could
    /// move to (none: it can't).
    var moveItems: () -> [NSMenuItem] = { [] }
    /// An app's "Open in Full Screen Window", and the commands only it has.
    var onOpenInWindow: (() -> Void)?
    var appItems: () -> [NSMenuItem] = { [] }
    /// An app's title bar moves it, not the window: what's dragged (nil: a
    /// session's, or an app no chat has, whose title bar is the window's).
    enum AppDrag { case began, moved(NSPoint), ended(NSPoint, landed: Bool) }
    var dragged: () -> DeskItem? = { nil }
    var onAppDrag: ((AppDrag) -> Void)?
    private let grip = StripGrip()
    /// The layouts for the chat and its apps: an app's little map, a chat's ⋯ (empty: none).
    var layoutItems: () -> [NSMenuItem] = { [] }
    /// A session's Hide Apps / Show Apps (nil: it has none).
    var appsTitle: () -> String? = { nil }
    var onToggleApps: (() -> Void)?
    /// The window's sidebar and Files toggles, on the strips at its corners.
    var onToggleSidebar: (() -> Void)?
    var onToggleFiles: (() -> Void)?

    private let content = NSView()
    private let crumbs = NSView()
    private let nameCrumb = StripCrumb(symbol: nil, role: .title)
    private let branchCrumb = StripCrumb(symbol: "arrow.triangle.branch", role: .code, padding: 6)
    /// Where the session runs, as its section's icon says it: a blue
    /// "Sandbox" or an amber "This Mac" chip before the name (just its icon
    /// when narrow).
    private let boxCrumb = StripCrumb(symbol: "cube", role: .meta, padding: 6)
    private let macCrumb = StripCrumb(symbol: "laptopcomputer", role: .meta, padding: 6)
    private let viewSwitch = ViewModeSwitch()
    /// Everything that isn't on the bar.
    private let moreButton = StripIconButton()
    private let closeButton = StripIconButton()
    /// A little map of the desk with this app's part filled: the layouts.
    private let layoutButton = StripIconButton()
    /// A chat's Remote Control, on the bar only while it's on.
    private let remoteButton = StripIconButton()
    /// An app's own full-screen window: always on its bar.
    private let ownWindowButton = StripIconButton()
    /// The window's: the sidebar's toggle (top-left strip, sidebar hidden)
    /// and Files' (top-right strip).
    private let sidebarButton = StripIconButton()
    private let filesButton = StripIconButton()
    /// The session's badge, as the sidebar has it, or an app's glyph.
    private let badge = AgentBadgeView(side: 18, fontSize: 8, radius: 5)
    private let appGlyph = NSImageView()
    /// "● Claude is using it", after an app's name.
    private let userDot = StatusDotView()
    private let userLabel = NSTextField(labelWithString: "")
    /// The session's view (nil: it has the one).
    private var viewMode: PaneViewMode?
    /// Remote Control's state (nil: not a chat).
    private(set) var remoteState: Bool?
    /// The session's Stop / Restart (nil: none — no session, or a chat's,
    /// whose turn stops in its composer), enabled or not.
    private var stopSession: Bool?
    private var restartSession: Bool?

    private var colors = ThemeColors.lightBase
    private var access: SandboxAccess?
    private var folder: URL?
    private var git = GitStatus.empty
    private var diff = (added: 0, removed: 0)
    private var hasBranch = false
    private var gitTask: Task<Void, Never>?
    private var gitTimer: Timer?
    private var popover: NSPopover?
    private(set) var name: String?
    private(set) var condensing = PaneStripCondensing()

    /// Where the session runs (nil: no session, so no chip).
    var runner: AgentRunner? {
        didSet {
            guard runner != oldValue else { return }
            macCrumb.isHidden = runner != .mac
            boxCrumb.isHidden = runner != .sandbox
            needsLayout = true
        }
    }

    /// Several chats are up and this one isn't the one you're in: its name is quieter.
    var stepsBack = false { didSet { if stepsBack != oldValue { restyleName() } } }
    /// The window's colors (an app in use wears them).
    var desk: DeskColors? { didSet { if desk != oldValue { restyleUser(animated: false) } } }
    /// At the window's top-left with the sidebar hidden: room for the
    /// traffic lights, then the sidebar's toggle.
    var isWindowLeading = false {
        didSet { if isWindowLeading != oldValue { sidebarButton.isHidden = !isWindowLeading; needsLayout = true } }
    }
    /// The slim rail is beside it (`SidebarRail`): the traffic lights are over that.
    var isBesideRail = false { didSet { if isBesideRail != oldValue { needsLayout = true } } }
    private var sidebarButtonX: CGFloat { isBesideRail ? 6 : Self.trafficLightsWidth }
    /// At the window's top-right: the Files toggle.
    var isWindowTrailing = false {
        didSet { if isWindowTrailing != oldValue { filesButton.isHidden = !isWindowTrailing; needsLayout = true } }
    }
    /// Files shows: its toggle is tinted.
    var filesShown = false { didSet { restyleFiles() } }
    /// Close only with more than one pane (and only then on the bar).
    var canClose = false {
        didSet { if canClose != oldValue { closeButton.isHidden = !canClose; needsLayout = true } }
    }
    /// Where this app is on the desk (nil: nothing to arrange it with).
    var deskPosition: CGRect? {
        didSet {
            guard deskPosition != oldValue else { return }
            if let deskPosition { layoutButton.image = DeskMap.image(of: [deskPosition], filled: 0) }
            guard (deskPosition == nil) != (oldValue == nil) else { return }
            layoutButton.isHidden = deskPosition == nil
            needsLayout = true
        }
    }

    /// What the card shows, for its mark before the name.
    enum Shown: Equatable {
        /// A session (`tint`, `icon`: its own, if it has them).
        case session(AgentKind, tint: NSColor?, icon: SessionIcon? = nil)
        /// An app beside a chat (`DeskApp`), by what it is.
        case app(kind: String, symbol: String, tint: NSColor?)
        var isApp: Bool { if case .session = self { false } else { true } }
    }
    var shown: Shown? { didSet { if shown != oldValue { restyleMark() } } }

    /// The agent using this app now (nil: none): the bar says so, in color.
    var user: String? { didSet { if user != oldValue { restyleUser(animated: true) } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        clipsToBounds = true
        addSubview(content)
        crumbs.clipsToBounds = true
        content.addSubview(crumbs)
        for crumb in [nameCrumb, branchCrumb] { crumbs.addSubview(crumb) }
        nameCrumb.setAccessibilityIdentifier("pane-name")
        branchCrumb.onPress = { [weak self] crumb in self?.branchMenu().popUp(below: crumb) }
        branchCrumb.setAccessibilityIdentifier("context-branch")
        branchCrumb.isHidden = true
        boxCrumb.set(title: AgentRunner.sandbox.placeTitle, tip: "Runs in this folder’s sandbox. Click for what it can see.")
        boxCrumb.setAccessibilityLabel("Runs in a sandbox")
        boxCrumb.setAccessibilityIdentifier("pane-runs-in-sandbox")
        boxCrumb.onPress = { [weak self] crumb in self?.showSandbox(below: crumb) }
        boxCrumb.isHidden = true
        content.addSubview(boxCrumb)
        macCrumb.set(title: AgentRunner.mac.placeTitle, tip: Self.macTip)
        macCrumb.setAccessibilityLabel("Runs on this Mac")
        macCrumb.setAccessibilityIdentifier("pane-runs-on-mac")
        macCrumb.onPress = { [weak self] crumb in self?.macMenu().popUp(below: crumb) }
        macCrumb.isHidden = true
        content.addSubview(macCrumb)
        content.addSubview(viewSwitch)
        viewSwitch.onPick = { [weak self] mode in self?.onPickView?(mode) }
        viewSwitch.isHidden = true
        for (button, symbol, tip, action, id) in [
            (moreButton, "ellipsis", "More: the canvases, Remote Control, the sandbox and folder, splits",
             #selector(moreClicked), "pane-more"),
            (layoutButton, "rectangle.split.2x1", "Layout", #selector(layoutClicked), "pane-layout"),
            (closeButton, "xmark", "Close Pane (⌥⌘W)", #selector(closeClicked), "pane-close"),
            (ownWindowButton, "arrow.up.left.and.arrow.down.right", "Open in Full Screen Window",
             #selector(ownWindowClicked), "pane-own-window"),
            (sidebarButton, "sidebar.left", "Show Sidebar (⌃⌘S)", #selector(sidebarClicked), "window-show-sidebar"),
            (filesButton, "sidebar.right", "Show or Hide Files (⇧⌥⌘0)", #selector(filesClicked), "window-files"),
        ] {
            button.configureSymbol(symbol, label: tip, pointSize: Self.controlSymbol, weight: .regular, tint: nil,
                                   target: self, action: action, id: id)
            content.addSubview(button)
        }
        closeButton.isHidden = true
        layoutButton.isHidden = true
        ownWindowButton.isHidden = true
        sidebarButton.isHidden = true
        filesButton.isHidden = true
        content.addSubview(remoteButton)
        remoteButton.isHidden = true
        userLabel.font = .role(.meta)
        userLabel.lineBreakMode = .byTruncatingTail
        userLabel.setAccessibilityIdentifier("pane-app-user")
        appGlyph.imageScaling = .scaleProportionallyUpOrDown
        badge.translatesAutoresizingMaskIntoConstraints = true
        for v in [badge, appGlyph, userDot, userLabel] as [NSView] { v.isHidden = true; content.addSubview(v) }

        grip.isHidden = true
        grip.setAccessibilityElement(false)   // (View ▸ Arrange has the same)
        grip.toolTip = "Drag it to another place on the desk, or off it"
        grip.item = { [weak self] in self?.dragged() }
        grip.picture = { [weak self] in self?.dragPicture() }
        grip.onDrag = { [weak self] in self?.onAppDrag?($0) }
        content.addSubview(grip)

        restyleRemote()
        // Commits and edits happen behind our back: re-read the branch now and then.
        gitTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                // Not for a window nobody can see (behind others, minimized, another Space).
                guard let self, let window = self.window, window.occlusionState.contains(.visible),
                      !self.isHiddenOrHasHiddenAncestor else { return }
                // (While you're in another app, less often.)
                guard NSApp.isActive || Date.now.timeIntervalSince(self.gitLookedAt) > 14 else { return }
                self.refreshGit()
            }
        }
        gitTimer?.tolerance = 1
        applyTheme(colors)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The strip is the window's title bar: its background moves the window,
    /// and a double-click there does what the title bar's does.
    override var mouseDownCanMoveWindow: Bool { true }
    override func mouseDown(with event: NSEvent) {
        guard let window else { return super.mouseDown(with: event) }
        if event.clickCount == 2 { return Self.titleBarDoubleClick(window) }
        window.performDrag(with: event)
    }

    /// System Settings ▸ Desktop & Dock ▸ "Double-click a window's title bar to".
    static func titleBarDoubleClick(_ window: NSWindow) {
        switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
        case "Minimize": window.performMiniaturize(nil)
        case "None": break
        default: window.performZoom(nil)
        }
    }

    func stop() { gitTimer?.invalidate(); gitTimer = nil }

    // MARK: Content

    /// Show `folder` as seen by its sandbox; the branch follows on its own.
    func update(folder: URL, access: SandboxAccess) {
        self.access = access
        guard folder != self.folder else { return needsLayout = true }
        self.folder = folder
        hasBranch = false
        needsLayout = true
        refreshGit()
    }

    /// What the pane shows, by name (nil: nothing).
    func setName(_ name: String?) {
        guard name != self.name else { return }
        self.name = name
        nameCrumb.set(title: name ?? "", tip: name ?? "")
        restyleName()
        needsLayout = true
    }

    /// The view switch shows the session's current view (nil: no switch).
    func setViewMode(_ mode: PaneViewMode?) {
        viewMode = mode
        if let mode { viewSwitch.mode = mode }
        needsLayout = true
    }

    private var gitLookedAt = Date.distantPast
    /// Re-read the branch and its line counts (cheap; also on a slow tick).
    func refreshGit() {
        guard let folder, gitTask == nil else { return }
        gitTask = Task(priority: .utility) { [weak self] in
            let (status, numstat) = await Self.gitFacts(for: folder)
            guard let self else { return }
            self.gitTask = nil
            // Moved to another folder meanwhile: this is old news; read that one.
            guard self.folder == folder else { self.refreshGit(); return }
            self.gitLookedAt = .now
            var added = 0, removed = 0
            for line in (numstat ?? "").split(separator: "\n") {
                let cols = line.split(separator: "\t")
                if cols.count >= 2 { added += Int(cols[0]) ?? 0; removed += Int(cols[1]) ?? 0 }
            }
            guard status != self.git || self.diff != (added, removed) || self.hasBranch != (status.repoRoot != nil) else { return }
            self.git = status
            self.diff = (added, removed)
            self.hasBranch = status.repoRoot != nil
            self.restyleBranch()
            self.needsLayout = true
        }
    }

    /// A folder's git status and line counts, shared by the strips showing it
    /// (two panes on one folder ran git twice every 5 s): an answer from the
    /// last few seconds is still the answer.
    private static var recentGit: [URL: (at: Date, status: GitStatus, numstat: String?)] = [:]

    private static func gitFacts(for folder: URL) async -> (GitStatus, String?) {
        if let recent = recentGit[folder], Date.now.timeIntervalSince(recent.at) < 4 { return (recent.status, recent.numstat) }
        let status = await GitStatus.load(for: folder)
        let numstat = status.repoRoot == nil ? nil : await GitStatus.numstat(for: folder)
        recentGit = recentGit.filter { Date.now.timeIntervalSince($0.value.at) < 60 }
        recentGit[folder] = (.now, status, numstat)
        return (status, numstat)
    }

    private var branchName: String { git.branch ?? "detached" }

    static let macTip = "Runs on this Mac, not in a sandbox: as you, in this folder. "
        + "It can open and change anything you can, so it asks before edits and commands."

    /// The "Mac" chip's menu (and ⋯'s Runs on This Mac): what that means,
    /// and this session's way to the sandbox.
    private func macMenuItems() -> [NSMenuItem] {
        let what = NSMenuItem("Runs on This Mac, as You", symbol: "laptopcomputer")
        what.isEnabled = false
        what.toolTip = Self.macTip
        let moves = moveItems()
        return moves.isEmpty ? [what] : [what, .separator()] + moves
    }

    private func macMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.items = macMenuItems()
        return menu
    }

    private func restyleBranch() {
        let title = NSMutableAttributedString(string: branchName, attributes: [
            .font: NSFont.role(.code), .foregroundColor: colors.stripCrumb])
        if diff.added + diff.removed > 0 {
            title.append(NSAttributedString(string: " ", attributes: [.font: NSFont.role(.code)]))
            title.append(.diffCounts(added: diff.added, removed: diff.removed))
        }
        let n = git.changes.count
        branchCrumb.set(attributedTitle: title,
                        tip: "Branch \(git.branch ?? "(detached HEAD)") in \(git.repoRoot ?? "")"
                            + (n > 0 ? " — \(n) changed file\(n == 1 ? "" : "s"), +\(diff.added) −\(diff.removed) lines"
                                     : " — no changes"))
        branchCrumb.setAccessibilityLabel(Self.branchAccessibilityLabel(branchName, added: diff.added, removed: diff.removed))
    }

    private func restyleName() {
        nameCrumb.label.textColor = user != nil ? desk?.barInk ?? colors.stripName : stepsBack ? colors.stripCrumb : colors.stripName
    }

    private func restyleMark() {
        badge.isHidden = true
        appGlyph.isHidden = true
        func glyph(_ symbol: String, _ what: String) {
            appGlyph.image = NSImage(systemSymbolName: symbol, accessibilityDescription: what)?
                .withSymbolConfiguration(.init(pointSize: Self.controlSymbol, weight: .medium))
            appGlyph.isHidden = false
        }
        switch shown {
        case .session(let agent, let tint, let icon)?:
            badge.configure(agent, tint: tint, icon: icon)
            badge.isHidden = false
        case .app(let kind, let symbol, _)?: glyph(symbol, kind)
        case nil: break
        }
        let app = shown?.isApp == true
        ownWindowButton.isHidden = !app
        closeButton.toolTip = app ? "Hide (its row under the chat shows it again)" : "Close Pane (⌥⌘W)"
        closeButton.setAccessibilityLabel(app ? "Hide" : "Close Pane")
        restyleUser(animated: false)
        needsLayout = true
    }

    /// Who's using the app: the bar's color, its ink, and the words.
    private func restyleUser(animated: Bool) {
        let used = user != nil, desk = used ? desk : nil
        userDot.isHidden = !used
        userLabel.isHidden = !used
        if let user { userLabel.stringValue = "\(user) is using it" }
        userDot.color = .sessionWorking
        userLabel.textColor = desk?.workInk ?? colors.stripCrumb
        layer?.fade("backgroundColor", to: (desk?.workBar ?? colors.stripFill).cgColor, animated: animated)
        let ink = desk?.workInk ?? colors.stripCrumb, hover = desk?.barInk.withAlphaComponent(0.1) ?? colors.stripHover
        for b in [moreButton, layoutButton, closeButton, ownWindowButton, sidebarButton] {
            b.contentTintColor = ink
            b.hoverColor = hover
        }
        appGlyph.contentTintColor = if case .app(_, _, let tint?)? = shown { tint } else { ink }
        restyleName()
        restyleFiles()
        needsLayout = true
    }

    /// What VoiceOver hears for the branch crumb: its name, and the lines
    /// changed (with "line" agreeing with the count).
    static func branchAccessibilityLabel(_ branch: String, added: Int, removed: Int) -> String {
        guard added + removed > 0 else { return branch }
        let counts = String(AttributedString(localized: "^[\(added) line](inflect: true) added, \(removed) removed").characters)
        return "\(branch), \(counts)"
    }

    // MARK: Theme and focus

    func applyTheme(_ c: ThemeColors) {
        colors = c
        for crumb in [nameCrumb, branchCrumb] {
            crumb.tint = c.stripCrumb
            crumb.hoverColor = c.stripHover
        }
        branchCrumb.restingColor = c.stripTrack
        macCrumb.tint = .systemOrange
        macCrumb.restingColor = NSColor.systemOrange.withAlphaComponent(0.14)
        macCrumb.hoverColor = NSColor.systemOrange.withAlphaComponent(0.24)
        boxCrumb.tint = .systemBlue
        boxCrumb.restingColor = NSColor.systemBlue.withAlphaComponent(0.14)
        boxCrumb.hoverColor = NSColor.systemBlue.withAlphaComponent(0.24)
        for b in [remoteButton, filesButton] {
            b.contentTintColor = c.stripCrumb
            b.hoverColor = c.stripHover
        }
        restyleRemote()
        viewSwitch.applyTheme(c)
        if hasBranch { restyleBranch() }
        restyleUser(animated: false)   // (the bar's fill, the name and the rest of the controls)
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        content.frame = bounds
        let width = bounds.width, height = bounds.height
        condensing = PaneStripCondensing(width: width)

        // Controls, right to left: fixed, whatever the crumbs need.
        let y = ((height - Self.controlSize) / 2).rounded()
        var x = width - Self.sidePadding + 2
        func place(_ button: NSView) {
            x -= Self.controlSize
            button.frame = NSRect(x: x, y: y, width: Self.controlSize, height: Self.controlSize)
            x -= Self.controlGap
        }
        // The window's Files toggle, at its far end.
        if !filesButton.isHidden { place(filesButton); x -= 4 }
        if !closeButton.isHidden { place(closeButton) }
        if !ownWindowButton.isHidden { place(ownWindowButton) }
        place(moreButton)
        if !layoutButton.isHidden { place(layoutButton) }
        if !remoteButton.isHidden { place(remoteButton) }
        x += Self.controlGap
        viewSwitch.isHidden = viewMode == nil || !condensing.switches
        if !viewSwitch.isHidden {
            x -= 6 + ViewModeSwitch.size.width
            viewSwitch.frame = NSRect(origin: NSPoint(x: x, y: ((height - ViewModeSwitch.size.height) / 2).rounded()),
                                      size: ViewModeSwitch.size)
        }
        // Where it runs, before the controls (narrow: just the icon).
        if let chip = runner.map({ $0 == .mac ? macCrumb : boxCrumb }) {
            chip.showsLabel = condensing.branch
            let w = chip.naturalWidth
            x -= 6 + w
            chip.frame = NSRect(x: x, y: ((height - StripCrumb.height) / 2).rounded(), width: w, height: StripCrumb.height)
        }

        // The traffic lights and the sidebar's toggle, at the window's top-left.
        var leading = Self.sidePadding
        if isWindowLeading {
            sidebarButton.frame = NSRect(x: sidebarButtonX, y: y, width: Self.controlSize, height: Self.controlSize)
            leading = sidebarButtonX + Self.controlSize + 6
        }
        // What it is, before the name.
        for (mark, side) in [(badge as NSView, CGFloat(18)), (appGlyph, 15)] where !mark.isHidden {
            mark.frame = NSRect(x: leading + 2, y: ((height - side) / 2).rounded(), width: side, height: side)
            leading += side + 3
        }
        // The name, then the branch chip while there's room; the chip gives way first.
        let crumbsWidth = max(x - Self.crumbsGap - leading, 0)
        crumbs.frame = NSRect(x: leading, y: 0, width: crumbsWidth, height: height)
        // Its own view, there or not: whether a click moves the window is asked once per view.
        grip.isHidden = shown?.isApp != true || dragged() == nil
        let start = isWindowLeading ? sidebarButtonX + Self.controlSize + 6 : 0
        grip.frame = NSRect(x: start, y: 0, width: max(x - 4 - start, 0), height: height)
        let showsBranch = hasBranch && condensing.branch && shown?.isApp != true
        branchCrumb.isHidden = !showsBranch
        nameCrumb.isHidden = name == nil
        let items = [showsBranch ? branchCrumb : nil, name == nil ? nil : nameCrumb].compactMap { $0 }
        let natural = items.map { $0 === nameCrumb ? max($0.naturalWidth, Self.nameMinWidth) : $0.naturalWidth }
        let minimum = items.map { $0 === nameCrumb ? Self.nameMinWidth : min($0.naturalWidth, 48) }
        let gaps = items.count > 1 ? Self.chipGap : 0
        let widths = Self.crumbWidths(natural: natural, minimum: minimum, room: crumbsWidth - gaps)
        let crumbY = ((height - StripCrumb.height) / 2).rounded()
        // Laid out left to right: the name first.
        var cx: CGFloat = 0
        for (crumb, w) in zip(items, widths).reversed() {
            crumb.frame = NSRect(x: cx, y: crumbY, width: w, height: StripCrumb.height)
            cx += w + Self.chipGap
        }
        // Who's using it: its words go before its dot does.
        guard user != nil else { return }
        let userX = leading + cx, room = x - Self.crumbsGap - userX
        userDot.isHidden = room < 7
        userDot.frame = NSRect(x: userX, y: ((height - 7) / 2).rounded(), width: 7, height: 7)
        let size = userLabel.fittingSize
        userLabel.isHidden = room < 60
        userLabel.frame = NSRect(x: userX + 12, y: ((height - size.height) / 2).rounded(),
                                 width: min(ceil(size.width), max(room - 12, 0)), height: size.height)
    }

    /// The crumbs' widths in `room`: each its natural width while they fit;
    /// when they don't, the least specific gives way first (the crumbs are in
    /// priority order, lowest first), each down to its minimum. Whatever still
    /// doesn't fit is clipped at the controls.
    static func crumbWidths(natural: [CGFloat], minimum: [CGFloat], room: CGFloat) -> [CGFloat] {
        var widths = natural
        var excess = natural.reduce(0, +) - room
        for i in widths.indices where excess > 0 {
            let give = min(excess, max(widths[i] - minimum[i], 0))
            widths[i] -= give
            excess -= give
        }
        return widths
    }

    /// What follows the pointer: its mark and its name.
    private func dragPicture() -> NSImage? {
        let title = NSAttributedString(string: name ?? "", attributes: [.font: NSFont.role(.bodyEmphasis), .foregroundColor: colors.stripName])
        let width = min(ceil(title.size().width), 220), side: CGFloat = 15, height: CGFloat = 30
        let mark = appGlyph.image, tint = appGlyph.contentTintColor ?? colors.stripCrumb, fill = colors.stripFill
        return NSImage(size: NSSize(width: 10 + side + 7 + width + 12, height: height), flipped: false) { r in
            fill.setFill()
            NSBezierPath(roundedRect: r, xRadius: 8, yRadius: 8).fill()
            if let mark {
                let drawn = NSImage(size: NSSize(width: side, height: side), flipped: false) { box in
                    let scale = min(box.width / mark.size.width, box.height / mark.size.height, 1)
                    let size = NSSize(width: mark.size.width * scale, height: mark.size.height * scale)
                    mark.draw(in: NSRect(x: (box.width - size.width) / 2, y: (box.height - size.height) / 2, width: size.width, height: size.height))
                    tint.set()
                    box.fill(using: .sourceAtop)
                    return true
                }
                drawn.draw(in: NSRect(x: 10, y: (height - side) / 2, width: side, height: side))
            }
            title.draw(with: NSRect(x: 10 + side + 7, y: (height - title.size().height) / 2, width: width, height: title.size().height),
                       options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            return true
        }
    }

    // MARK: Actions

    @objc private func moreClicked() { moreMenu().popUp(below: moreButton) }
    @objc private func layoutClicked() {
        let menu = NSMenu()
        menu.items = layoutItems()
        menu.popUp(below: layoutButton)
    }
    @objc private func closeClicked() { onClose?() }
    @objc private func remoteClicked() { onRemote?(remoteButton) }
    @objc private func ownWindowClicked() { onOpenInWindow?() }
    @objc private func sidebarClicked() { onToggleSidebar?() }
    @objc private func filesClicked() { onToggleFiles?() }

    /// The Files toggle: tinted while Files shows.
    private func restyleFiles() {
        filesButton.contentTintColor = filesShown ? .controlAccentColor : user != nil ? desk?.workInk ?? colors.stripCrumb : colors.stripCrumb
        filesButton.setAccessibilityValue(filesShown ? "on" : "off")
    }

    /// A chat's Remote Control: on or off (nil: not a chat). The bar shows its
    /// antenna only while it's on; ⋯ has it either way.
    func setRemote(_ on: Bool?) {
        guard on != remoteState else { return }
        remoteState = on
        let shown = on == true
        if remoteButton.isHidden == shown { remoteButton.isHidden = !shown; needsLayout = true }
        restyleRemote()
    }

    private func restyleRemote() {
        remoteButton.configureSymbol("antenna.radiowaves.left.and.right",
                                     label: "Remote Control is on — click for this chat's address",
                                     pointSize: Self.controlSymbol, weight: .regular, tint: .controlAccentColor,
                                     target: self, action: #selector(remoteClicked), id: "pane-remote")
        remoteButton.setAccessibilityValue(remoteState == true ? "on" : "off")
    }

    /// The session's controls (in ⋯): nil leaves one out (no session; a
    /// chat's Stop is its composer's), else enabled or not.
    func setSessionControls(stop: Bool?, restart: Bool?) {
        stopSession = stop
        restartSession = restart
    }

    private func showSandbox(below anchor: NSView) {
        guard let access else { return }
        NSPopover.toggle(&popover, below: anchor) { .hosting(SandboxAccessPopover(access: access)) }
    }

    /// Its own Finder window, showing the folder's contents.
    private func revealFolder() {
        guard let folder else { return }
        NSWorkspace.shared.open(folder)
    }

    private func branchMenuItems() -> [NSMenuItem] {
        guard git.repoRoot != nil else { return [] }
        let n = git.changes.count
        var items = [n == 0 ? NSMenuItem("Show Files") { [weak self] in self?.onShowFiles?(false) }
                     : NSMenuItem("Show \(n) Changed File\(n == 1 ? "" : "s")") { [weak self] in self?.onShowFiles?(true) }]
        if let branch = git.branch {
            items.append(NSMenuItem("Copy Branch Name") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(branch, forType: .string)
            })
        }
        return items
    }

    private func branchMenu() -> NSMenu {
        let menu = NSMenu()
        menu.items = branchMenuItems()
        return menu
    }

    /// ⋯: the session's things, then where it runs, then the pane's.
    private func moreMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, symbol: String, key: String = "", modifiers: NSEvent.ModifierFlags = .command,
                 enabled: Bool = true, _ handler: @escaping () -> Void) {
            let item = NSMenuItem(title, handler: handler)
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            if !key.isEmpty { item.keyEquivalent = key; item.keyEquivalentModifierMask = modifiers }
            item.isEnabled = enabled
            menu.addItem(item)
        }
        func separate() { if let last = menu.items.last, !last.isSeparatorItem { menu.addItem(.separator()) } }
        // The session's.
        if let viewMode {
            let other: PaneViewMode = viewMode == .chat ? .terminal : .chat
            add(other == .chat ? "Show as Chat" : "Show as Terminal", symbol: other == .chat ? "bubble.left" : "terminal") { [weak self] in
                self?.onPickView?(other)
            }
        }
        if let title = appsTitle() {
            add(title, symbol: "rectangle.split.2x1") { [weak self] in self?.onToggleApps?() }
        }
        if shown?.isApp == true {
            add("Open in Full Screen Window", symbol: "arrow.up.left.and.arrow.down.right") { [weak self] in self?.onOpenInWindow?() }
            appItems().forEach(menu.addItem)
        }
        if let on = remoteState {
            add(on ? "Remote Control…" : "Turn On Remote Control…", symbol: "antenna.radiowaves.left.and.right") { [weak self] in
                guard let self else { return }
                self.onRemote?(self.remoteButton.isHidden ? self.moreButton : self.remoteButton)
            }
        }
        if let stop = stopSession {
            add("Stop the Session", symbol: "stop.fill", key: ".", enabled: stop) { [weak self] in self?.onStopSession?() }
        }
        if let restart = restartSession {
            add("Restart the Session", symbol: "arrow.clockwise", key: "r", enabled: restart) { [weak self] in
                self?.onRestartSession?()
            }
        }
        // Where it runs.
        separate()
        if runner == .mac {
            let item = NSMenuItem("Runs on This Mac", symbol: "laptopcomputer", submenu: macMenuItems())
            item.submenu?.autoenablesItems = false
            menu.addItem(item)
        } else if let access {
            add("Sandbox “\(access.sandbox)”…", symbol: "cube") { [weak self] in
                guard let self else { return }
                self.showSandbox(below: self.moreButton)
            }
            moveItems().forEach(menu.addItem)
        }
        if let folder {
            add("Open “\(folder.lastPathComponent)” in Finder", symbol: "folder") { [weak self] in self?.revealFolder() }
        }
        if hasBranch {
            let counts = diff.added + diff.removed > 0 ? "  +\(diff.added) −\(diff.removed)" : ""
            menu.addItem(NSMenuItem(branchName + counts, symbol: "arrow.triangle.branch", submenu: branchMenuItems()))
        }
        // The pane's.
        separate()
        let layouts = shown?.isApp == true ? [] : layoutItems()   // (an app's are on its map)
        if !layouts.isEmpty { menu.addItem(NSMenuItem("Layout", symbol: "rectangle.3.group", submenu: layouts)) }
        add("Split Right", symbol: "rectangle.split.2x1", key: "d") { [weak self] in self?.onSplitRight?() }
        add("Split Down", symbol: "rectangle.split.1x2", key: "d", modifiers: [.command, .shift]) { [weak self] in
            self?.onSplitDown?()
        }
        add(shown?.isApp == true ? "Hide" : "Close Pane", symbol: "xmark", key: "w", modifiers: [.command, .option], enabled: canClose) { [weak self] in
            self?.onClose?()
        }
        return menu
    }

    #if DEBUG
    /// Self-test: which of the window's toggles this strip has, and Files' state.
    var debugWindowToggles: (sidebar: Bool, files: Bool, filesOn: Bool, crumbsX: CGFloat) {
        layoutSubtreeIfNeeded()
        return (!sidebarButton.isHidden, !filesButton.isHidden, filesShown, crumbs.frame.minX)
    }
    #endif
}

extension NSMenu {
    @MainActor func popUp(below view: NSView) {
        popUp(positioning: nil, at: NSPoint(x: 0, y: view.isFlipped ? view.bounds.maxY + 4 : -4), in: view)
    }
}

private extension GitStatus {
    /// Lines added/removed vs HEAD (tracked files), like a PR's +/- count; off
    /// the main actor.
    @concurrent static func numstat(for folder: URL) async -> String? {
        git(["-C", folder.path, "diff", "--numstat", "HEAD"])
    }
}

// MARK: - Pieces

/// An app's title, to drag it by. Over the name and the empty part of the bar,
/// under none of its controls.
@MainActor
final class StripGrip: NSView, NSDraggingSource {
    var item: () -> DeskItem? = { nil }
    var picture: () -> NSImage? = { nil }
    var onDrag: ((PaneStripView.AppDrag) -> Void)?
    private var pressed: NSEvent?

    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2, let window { return PaneStripView.titleBarDoubleClick(window) }
        pressed = event
    }
    override func mouseUp(with event: NSEvent) { pressed = nil }
    override func mouseDragged(with event: NSEvent) {
        guard let pressed, hypot(event.locationInWindow.x - pressed.locationInWindow.x, event.locationInWindow.y - pressed.locationInWindow.y) > 4,
              let item = item(), let picture = picture() else { return }
        self.pressed = nil
        let dragged = NSDraggingItem(pasteboardWriter: item.pasteboardItem), at = convert(event.locationInWindow, from: nil)
        dragged.setDraggingFrame(NSRect(x: at.x + 10, y: at.y - picture.size.height - 6, width: picture.size.width, height: picture.size.height), contents: picture)
        beginDraggingSession(with: [dragged], event: pressed, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }
    func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
        session.animatesToStartingPositionsOnCancelOrFail = false
        onDrag?(.began)
    }
    func draggingSession(_ session: NSDraggingSession, movedTo screenPoint: NSPoint) { onDrag?(.moved(screenPoint)) }
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        onDrag?(.ended(screenPoint, landed: operation != []))
    }
}

/// One crumb: an optional 12 pt symbol and a label, 24 pt high, with a hover
/// wash when it does something. Laid out by hand so the strip knows its width.
@MainActor
final class StripCrumb: NSView {
    static let height: CGFloat = 24
    private let padding: CGFloat
    private let iconGap: CGFloat = 5
    private let iconSize: CGFloat
    private let icon: NSImageView?
    let label = NSTextField(labelWithString: "")
    var onPress: ((StripCrumb) -> Void)?
    var tint: NSColor = .secondaryLabelColor {
        didSet { icon?.contentTintColor = tint; if !hasAttributedTitle { label.textColor = tint } }
    }
    var hoverColor: NSColor = .clear { didSet { updateHover() } }
    /// Its fill when the pointer isn't over it (a chip's).
    var restingColor: NSColor = .clear { didSet { updateHover() } }
    var showsLabel = true {
        didSet { if showsLabel != oldValue { label.isHidden = !showsLabel; needsLayout = true } }
    }
    private var hasAttributedTitle = false
    private var hovering = false { didSet { updateHover() } }
    private var pressed = false

    init(symbol: String?, role: TypeRole = .meta, iconSize: CGFloat = TypeRole.meta.symbolPointSize, padding: CGFloat = 7) {
        self.iconSize = iconSize
        self.padding = padding
        icon = symbol.map {
            NSImageView(image: NSImage(systemSymbolName: $0, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: iconSize, weight: .regular)) ?? NSImage())
        }
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        icon?.setAccessibilityElement(false)   // the crumb says what it is
        if let icon { addSubview(icon) }
        label.font = .role(role)
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.cell?.truncatesLastVisibleLine = true
        label.setAccessibilityElement(false)
        addSubview(label)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func set(title: String, tip: String) {
        hasAttributedTitle = false
        label.stringValue = title
        label.textColor = tint
        toolTip = tip
        setAccessibilityLabel(title)
        needsLayout = true
    }

    func set(attributedTitle: NSAttributedString, tip: String) {
        hasAttributedTitle = true
        label.attributedStringValue = attributedTitle
        toolTip = tip
        needsLayout = true
    }

    /// A text field's cell draws its text this far in from either side.
    private static let cellMargin: CGFloat = 2
    /// The text's own width (the cell's, less its margins; the intrinsic
    /// width is short of what the cell needs and would truncate).
    private var labelWidth: CGFloat { ceil((label.cell?.cellSize.width ?? label.intrinsicContentSize.width) - 2 * Self.cellMargin) }

    /// Its whole width: padding, icon, label (when shown), padding.
    var naturalWidth: CGFloat {
        var w = padding * 2
        if icon != nil { w += iconSize }
        if showsLabel, !label.stringValue.isEmpty { w += (icon != nil ? iconGap : 0) + labelWidth }
        return w
    }

    override func layout() {
        super.layout()
        layoutContent()
    }

    // The strip sets frames by hand: lay out with every new size, not on the next pass.
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layoutContent()
    }

    private func layoutContent() {
        var x = padding
        if let icon {
            icon.frame = NSRect(x: x, y: ((bounds.height - iconSize) / 2).rounded(), width: iconSize, height: iconSize)
            x += iconSize + iconGap
        }
        // The field draws its text inset by its cell's margin: the frame
        // reaches into the padding by that much, so the text sits where
        // `naturalWidth` measured it.
        let h = ceil(label.intrinsicContentSize.height)
        let textX = icon == nil ? padding : x
        label.frame = NSRect(x: textX - Self.cellMargin, y: ((bounds.height - h) / 2).rounded(),
                             width: max(bounds.width - textX - padding, 0) + 2 * Self.cellMargin, height: h)
    }

    // A button for VoiceOver when it does something; static text otherwise.
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { onPress == nil ? .staticText : .button }
    override func accessibilityPerformPress() -> Bool {
        guard let onPress else { return false }
        onPress(self)
        return true
    }

    /// Only our own area: AppKit keeps the tooltip's among `trackingAreas` too.
    private var hoverArea: NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) { hovering = onPress != nil }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) { pressed = onPress != nil }
    override func mouseUp(with event: NSEvent) {
        defer { pressed = false }
        guard pressed, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onPress?(self)
    }
    // Clicks on the label or icon are the crumb's.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, frame.contains(point) else { return nil }
        return self
    }

    private func updateHover() { layer?.backgroundColor = (hovering ? hoverColor : restingColor).cgColor }
}

/// A 24 pt symbol control with a hover wash (the strip's right-hand controls).
@MainActor
final class StripIconButton: NSButton {
    var hoverColor: NSColor = .clear
    /// Its fill while the pointer's away (a toggle held on); nil: none.
    var restingColor: NSColor? { didSet { updateHover() } }
    private var hovering = false { didSet { updateHover() } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 6
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isEnabled: Bool { didSet { alphaValue = isEnabled ? 1 : 0.45; if !isEnabled { hovering = false } } }

    /// Only our own area: AppKit keeps the tooltip's among `trackingAreas` too.
    private var hoverArea: NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) { hovering = isEnabled }
    override func mouseExited(with event: NSEvent) { hovering = false }
    private func updateHover() { layer?.backgroundColor = hovering ? hoverColor.cgColor : restingColor?.cgColor }
}

/// Chat | Terminal: two 26×20 segments on a track, the selected one raised.
/// It shows the session's current view; picking the other switches to it.
@MainActor
final class ViewModeSwitch: NSView {
    static let size = NSSize(width: 2 + 26 + 1 + 26 + 2, height: 24)
    var mode: PaneViewMode = .chat { didSet { restyle() } }
    var onPick: ((PaneViewMode) -> Void)?
    private let chatSegment = NSButton()
    private let terminalSegment = NSButton()
    private var colors = ThemeColors.lightBase

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 6
        for (segment, symbol, label, action, id) in [
            (chatSegment, "bubble.left", "Chat", #selector(chatPicked), "pane-view-chat"),
            (terminalSegment, "terminal", "Terminal", #selector(terminalPicked), "pane-view-terminal"),
        ] {
            segment.configureSymbol(symbol, label: "Show as \(label)", pointSize: 13, weight: .regular, tint: nil,
                                    target: self, action: action, id: id)
            segment.setButtonType(.pushOnPushOff)
            segment.wantsLayer = true
            segment.layer?.cornerRadius = 4
            segment.layer?.masksToBounds = false
            segment.layer?.shadowOffset = NSSize(width: 0, height: -1)
            segment.layer?.shadowRadius = 0.5
            addSubview(segment)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.radioGroup)
        setAccessibilityLabel("View as")
        setAccessibilityIdentifier("pane-view-switch")
        restyle()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        chatSegment.frame = NSRect(x: 2, y: 2, width: 26, height: 20)
        terminalSegment.frame = NSRect(x: 2 + 26 + 1, y: 2, width: 26, height: 20)
    }

    func applyTheme(_ c: ThemeColors) {
        colors = c
        restyle()
    }

    private func restyle() {
        layer?.backgroundColor = colors.stripTrack.cgColor
        for (segment, selected) in [(chatSegment, mode == .chat), (terminalSegment, mode == .terminal)] {
            segment.state = selected ? .on : .off
            segment.layer?.backgroundColor = selected ? colors.stripSegment.cgColor : nil
            segment.layer?.shadowColor = colors.stripSegmentShadow.cgColor
            segment.layer?.shadowOpacity = selected ? 1 : 0
            segment.contentTintColor = selected ? colors.stripName : colors.stripCrumb
            segment.setAccessibilityValue(selected)
        }
    }

    @objc private func chatPicked() { pick(.chat) }
    @objc private func terminalPicked() { pick(.terminal) }

    private func pick(_ picked: PaneViewMode) {
        defer { restyle() }   // (the button toggled itself; the session decides)
        guard picked != mode else { return }
        onPick?(picked)
    }
}

#if DEBUG
extension PaneStripView {
    /// Self-test: what the strip shows at its current width.
    struct DebugState {
        var height: CGFloat
        var condensing: PaneStripCondensing
        var branchShown, nameShown: Bool
        var nameWidth: CGFloat
        var viewMode: PaneViewMode?
        /// Remote Control's antenna and Close are on the bar.
        var remoteShown, closeShown: Bool
        /// Quieter: another chat is the one you're in.
        var dimmed: Bool
        /// "Claude is using it" (nil: nobody is).
        var user: String?
        /// The controls' frames in `view`'s coordinates.
        var controlFrames: [NSRect]
        /// The session's Stop / Restart (in ⋯): offered (and enabled), or nil.
        var stopSession: Bool?, restartSession: Bool?
    }

    func debugState(in view: NSView) -> DebugState {
        layoutSubtreeIfNeeded()
        let controls = [viewSwitch, ownWindowButton, remoteButton, layoutButton, moreButton, closeButton, filesButton]
            .filter { !$0.isHidden } as [NSView]
        return DebugState(
            height: bounds.height, condensing: condensing,
            branchShown: !branchCrumb.isHiddenOrHasHiddenAncestor && branchCrumb.frame.maxX <= crumbs.bounds.maxX + 0.5,
            nameShown: !nameCrumb.isHiddenOrHasHiddenAncestor, nameWidth: nameCrumb.isHidden ? 0 : nameCrumb.frame.width,
            viewMode: viewMode,
            remoteShown: !remoteButton.isHidden, closeShown: !closeButton.isHidden, dimmed: stepsBack,
            user: userLabel.isHidden ? nil : userLabel.stringValue,
            controlFrames: controls.map { $0.convert($0.bounds, to: view) },
            stopSession: stopSession, restartSession: restartSession)
    }

    /// Self-test: ⋯'s items ("" for a separator).
    var debugMoreMenuTitles: [String] { moreMenu().items.map { $0.isSeparatorItem ? "" : $0.title } }
}
#endif

