import AppKit
import SwiftUI

/// What a pane strip of a given width spells out: its name always, the
/// branch chip beside it while there's room (under 360 pt it's in ⋯ only).
/// The controls never shrink or move. Widths are the strip's own.
struct PaneStripCondensing: Equatable, Sendable {
    /// The branch chip shows.
    var branch = true

    static let branchBelow: CGFloat = 360

    init(branch: Bool = true) { self.branch = branch }

    init(width: CGFloat) { self.init(branch: width >= Self.branchBelow) }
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
    /// The focused pane's strip.
    var stripFill: NSColor { termMix(termIsDark ? 0.06 : 0.04) }
    /// A design pair's two strips (and the knob on their seam): `fill` a
    /// touch darker, or lighter in the dark.
    func stripPairShade(of fill: NSColor) -> NSColor {
        fill.blended(withFraction: termIsDark ? 0.05 : 0.035, of: termIsDark ? .white : .black) ?? fill
    }
    var stripCrumb: NSColor { termMix(0.7) }
    var stripName: NSColor { termText }
    var stripSeparator: NSColor { termMix(0.38) }
    var stripHover: NSColor { termText.withAlphaComponent(0.07) }
    /// The view switch's track and its selected segment.
    var stripTrack: NSColor { termText.withAlphaComponent(termIsDark ? 0.1 : 0.07) }
    var stripSegment: NSColor { termIsDark ? NSColor.white.withAlphaComponent(0.16) : .white }
    var stripSegmentShadow: NSColor { NSColor.black.withAlphaComponent(termIsDark ? 0.35 : 0.1) }
}

/// A pane's title strip, the window's title bar: one 38 pt line that never
/// wraps. On the left what the pane shows — its name, then the branch as a
/// chip (it gives way first); on the right Chat | Terminal, Remote Control's
/// antenna while it's on, ⋯ (everything else: the board, Remote Control,
/// Stop / Restart, the sandbox, the folder, the branch, the splits, Close),
/// Close itself while the window has several panes, and at the window's
/// top-right corner the Files toggle.
@MainActor
final class PaneStripView: NSView {
    /// Also the window's title bar (there's no toolbar): the traffic lights
    /// center in it.
    static let height: CGFloat = 38
    /// Room for the traffic lights, for a strip at the window's top-left
    /// while the sidebar is hidden.
    static let trafficLightsWidth: CGFloat = 72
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
    /// The "Mac" chip's Run Agents in a Sandbox.
    var onRunInSandbox: (() -> Void)?
    /// A board pane's "Open in Full Screen Window".
    var onBoardWindow: (() -> Void)?
    /// A session's Open Designer (its board).
    var onShowBoard: (() -> Void)?
    /// The Design button: turn design on, then show or put away the board.
    var onToggleDesign: (() -> Void)?
    /// A chat's canvas beside it: Hide Canvas (it's put away; the chat stays).
    var onHideCanvas: (() -> Void)?
    /// The window's sidebar and Files toggles, on the strips at its corners.
    var onToggleSidebar: (() -> Void)?
    var onToggleFiles: (() -> Void)?

    private let content = NSView()
    private let crumbs = NSView()
    private let nameCrumb = StripCrumb(symbol: nil, role: .title)
    private let branchCrumb = StripCrumb(symbol: "arrow.triangle.branch", role: .code, padding: 6)
    /// The session runs on this Mac, not in a sandbox (the Mac runner): an
    /// amber "Mac" chip before the name (just its laptop when narrow).
    private let macCrumb = StripCrumb(symbol: "laptopcomputer", role: .meta, padding: 6)
    private let viewSwitch = ViewModeSwitch()
    /// Everything that isn't on the bar.
    private let moreButton = StripIconButton()
    private let closeButton = StripIconButton()
    /// A chat's Remote Control, on the bar only while it's on.
    private let remoteButton = StripIconButton()
    /// A designer pane's own full-screen window: always on its bar.
    private let boardWindowButton = StripIconButton()
    /// The window's: the sidebar's toggle (top-left strip, sidebar hidden)
    /// and Files' (top-right strip).
    private let sidebarButton = StripIconButton()
    private let filesButton = StripIconButton()
    /// Design: a board beside the session, then show it or put it away.
    let designButton = StripIconButton()
    /// A design session's mark (chat side), or its board's palette.
    private let designBadge = AgentBadgeView(side: 18, fontSize: 8, radius: 5)
    private let boardGlyph = NSImageView()
    /// A chat's canvas beside it (`pairedCanvas`): what's on it, and its two
    /// actions spelled out.
    private let canvasLabel = ClickableLabel(labelWithString: "Canvas")
    private let fullscreenCanvasButton = StripIconButton()
    private let hideCanvasButton = StripIconButton()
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
    private var name: String?
    private var hovering = false
    private(set) var condensing = PaneStripCondensing()

    /// The session runs on this Mac (no sandbox): the "Mac" chip shows, and ⋯ says so.
    var runsOnMac = false {
        didSet { if runsOnMac != oldValue { macCrumb.isHidden = !runsOnMac; needsLayout = true } }
    }

    /// The pane has focus: the strip takes its fill.
    var isFocusedPane = true { didSet { updateEmphasis() } }
    /// Split windows dim the strips of the panes without focus.
    var dimsUnfocused = false { didSet { updateEmphasis() } }
    /// At the window's top-left with the sidebar hidden: room for the
    /// traffic lights, then the sidebar's toggle.
    var isWindowLeading = false {
        didSet { if isWindowLeading != oldValue { sidebarButton.isHidden = !isWindowLeading; needsLayout = true } }
    }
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
    /// Whether the pane shows a session, so ⋯ offers the session's board.
    var showsBoardButton = false
    /// Whether the pane shows a board (the designer): its full-screen
    /// window's button is on the bar, and in ⋯.
    var showsBoardWindowButton = false {
        didSet { if showsBoardWindowButton != oldValue { boardWindowButton.isHidden = !showsBoardWindowButton; needsLayout = true } }
    }

    /// A design session's pane, or its board's: a mark before the name in
    /// the session's color (its badge; the board's palette). Side by side
    /// (`seamSide`), the two strips share a slight shade and read as one.
    enum Design: Equatable {
        case chat(NSColor, AgentKind)
        case board(NSColor)
        var color: NSColor { switch self { case .chat(let c, _), .board(let c): c } }
    }
    var design: Design? { didSet { if design != oldValue { applyDesign() } } }

    /// The edge where a design pair's seam (and its link knob) meets this
    /// strip: the controls or the mark keep clear of it.
    enum SeamSide { case leading, trailing }
    var seamSide: SeamSide? { didSet { if seamSide != oldValue { needsLayout = true; updateEmphasis() } } }

    /// The Design button's state (nil: no button — a board's pane, or no session).
    enum DesignToggle: Equatable {
        /// Not a design yet.
        case off
        /// A design, in its color; its board showing, or put away.
        case on(NSColor, shown: Bool)
    }
    var designToggle: DesignToggle? { didSet { if designToggle != oldValue { restyleDesignToggle() } } }
    /// Room kept clear at the strip's edge on a pair's seam, past the usual padding.
    static let seamRoom: CGFloat = 16

    /// A chat's canvas beside its chat: the pair reads as one title strip,
    /// the chat's strip naming the session (its name, branch and controls)
    /// and this one, the canvas's half, carrying only the canvas's controls —
    /// "Canvas · Connections ▾" (its pages' menu), ⋯, Fullscreen Canvas and
    /// Hide Canvas — with no name, branch or mark of its own. What it says
    /// ("Canvas · <page>"); nil: not that.
    var pairedCanvas: String? { didSet { if pairedCanvas != oldValue { applyPairedCanvas() } } }
    /// The canvas's pages, for a click on its label (nil or empty: no menu).
    var canvasMenu: (() -> NSMenu?)?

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
        macCrumb.set(title: "Mac", tip: Self.macTip)
        macCrumb.setAccessibilityLabel("Runs on this Mac")
        macCrumb.setAccessibilityIdentifier("pane-runs-on-mac")
        macCrumb.onPress = { [weak self] crumb in self?.macMenu().popUp(below: crumb) }
        macCrumb.isHidden = true
        content.addSubview(macCrumb)
        content.addSubview(viewSwitch)
        viewSwitch.onPick = { [weak self] mode in self?.onPickView?(mode) }
        viewSwitch.isHidden = true
        for (button, symbol, tip, action, id) in [
            (moreButton, "ellipsis", "More: the board, Remote Control, the sandbox and folder, splits",
             #selector(moreClicked), "pane-more"),
            (closeButton, "xmark", "Close Pane (⌥⌘W)", #selector(closeClicked), "pane-close"),
            (boardWindowButton, "arrow.up.left.and.arrow.down.right", "Open in Full Screen Window",
             #selector(boardWindowClicked), "pane-board-window"),
            (designButton, "paintpalette", "Design", #selector(designClicked), "pane-design"),
            (sidebarButton, "sidebar.left", "Show Sidebar (⌃⌘S)", #selector(sidebarClicked), "window-show-sidebar"),
            (filesButton, "sidebar.right", "Show or Hide Files (⇧⌥⌘0)", #selector(filesClicked), "window-files"),
        ] {
            button.configureSymbol(symbol, label: tip, pointSize: Self.controlSymbol, weight: .regular, tint: nil,
                                   target: self, action: action, id: id)
            content.addSubview(button)
        }
        closeButton.isHidden = true
        boardWindowButton.isHidden = true
        designButton.isHidden = true
        designButton.setAccessibilityLabel("Design")
        sidebarButton.isHidden = true
        filesButton.isHidden = true
        content.addSubview(remoteButton)
        remoteButton.isHidden = true
        for (button, title, symbol, tip, action, id) in [
            (fullscreenCanvasButton, "Fullscreen Canvas", "arrow.up.left.and.arrow.down.right",
             "Show the canvas in its own full-screen window", #selector(boardWindowClicked), "pane-canvas-fullscreen"),
            (hideCanvasButton, "Hide Canvas", "rectangle.righthalf.inset.filled.arrow.right",
             "Put the canvas away (the chat stays; its Design button brings it back)", #selector(hideCanvasClicked),
             "pane-canvas-hide"),
        ] {
            button.isBordered = false
            button.title = title
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: Self.controlSymbol - 2, weight: .regular))
            button.imagePosition = .imageLeading
            button.imageHugsTitle = true
            button.target = self
            button.action = action
            button.toolTip = tip
            button.setAccessibilityLabel(title)
            button.setAccessibilityIdentifier(id)
            button.isHidden = true
            content.addSubview(button)
        }
        canvasLabel.font = .role(.meta)
        canvasLabel.lineBreakMode = .byTruncatingTail
        canvasLabel.isHidden = true
        canvasLabel.setAccessibilityIdentifier("pane-canvas-label")
        canvasLabel.onClick = { [weak self] in self?.canvasLabelClicked() }
        content.addSubview(canvasLabel)
        designBadge.translatesAutoresizingMaskIntoConstraints = true
        boardGlyph.image = NSImage(systemSymbolName: "paintpalette", accessibilityDescription: "Board")?
            .withSymbolConfiguration(.init(pointSize: Self.controlSymbol, weight: .medium))
        boardGlyph.imageScaling = .scaleProportionallyUpOrDown
        for v in [designBadge, boardGlyph] as [NSView] { v.isHidden = true; content.addSubview(v) }

        restyleRemote()
        // Commits and edits happen behind our back: re-read the branch now and then.
        gitTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                // Not for a window nobody can see (behind others, minimized, another Space).
                guard let self, let window = self.window, window.occlusionState.contains(.visible),
                      !self.isHiddenOrHasHiddenAncestor else { return }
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
        viewSwitch.isHidden = mode == nil
        if let mode { viewSwitch.mode = mode }
        needsLayout = true
    }

    /// Re-read the branch and its line counts (cheap; also on a slow tick).
    func refreshGit() {
        guard let folder, gitTask == nil else { return }
        gitTask = Task(priority: .utility) { [weak self] in
            let (status, numstat) = await Self.gitFacts(for: folder)
            guard let self else { return }
            self.gitTask = nil
            // Moved to another folder meanwhile: this is old news; read that one.
            guard self.folder == folder else { self.refreshGit(); return }
            self.git = status
            var added = 0, removed = 0
            for line in (numstat ?? "").split(separator: "\n") {
                let cols = line.split(separator: "\t")
                if cols.count >= 2 { added += Int(cols[0]) ?? 0; removed += Int(cols[1]) ?? 0 }
            }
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

    static let macTip = "Runs on this Mac, not in a sandbox: as you, in this folder, with your own ~/.claude. "
        + "It can open and change anything you can, so it asks before edits and commands."

    /// The "Mac" chip's menu (and ⋯'s Runs on This Mac): what that means,
    /// and the way back to a sandbox.
    private func macMenuItems() -> [NSMenuItem] {
        let what = NSMenuItem("Runs on This Mac, as You", symbol: "laptopcomputer")
        what.isEnabled = false
        what.toolTip = Self.macTip
        let back = NSMenuItem("Run This Folder’s Agents in a Sandbox") { [weak self] in self?.onRunInSandbox?() }
        back.image = NSImage(systemSymbolName: "cube", accessibilityDescription: nil)
        return [what, .separator(), back]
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
        // A design's board names itself quietly: the chat beside it is the subject.
        if case .board? = design { nameCrumb.label.textColor = colors.stripCrumb } else { nameCrumb.label.textColor = colors.stripName }
    }

    private func applyPairedCanvas() {
        let on = pairedCanvas != nil
        for v in [canvasLabel, fullscreenCanvasButton, hideCanvasButton] as [NSView] { v.isHidden = !on }
        crumbs.isHidden = on
        if let text = pairedCanvas { canvasLabel.stringValue = text }
        restyleCanvasButtons()
        applyDesign()
    }

    /// The canvas's pages, under its label.
    private func canvasLabelClicked() {
        guard let menu = canvasMenu?(), !menu.items.isEmpty else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: canvasLabel.isFlipped ? canvasLabel.bounds.height + 4 : -4), in: canvasLabel)
    }

    private func restyleCanvasButtons() {
        canvasLabel.textColor = colors.stripCrumb
        // A menu of its pages: a chevron after the label says so.
        if let text = pairedCanvas, text != "Canvas" {
            let title = NSMutableAttributedString(string: text + " ", attributes: [
                .font: NSFont.role(.meta), .foregroundColor: colors.stripCrumb])
            if let chevron = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 8, weight: .semibold)) {
                let attachment = NSTextAttachment()
                attachment.image = chevron
                title.append(NSAttributedString(attachment: attachment))
            }
            canvasLabel.attributedStringValue = title
        }
        for button in [fullscreenCanvasButton, hideCanvasButton] {
            button.attributedTitle = NSAttributedString(string: button.title, attributes: [
                .font: NSFont.role(.meta, weight: .medium), .foregroundColor: colors.stripName])
            button.contentTintColor = colors.stripName
            button.hoverColor = colors.stripHover
            button.restingColor = colors.stripTrack
        }
    }

    private func applyDesign() {
        designBadge.isHidden = true
        boardGlyph.isHidden = true
        switch design {
        case .chat(let color, let agent)?:
            designBadge.configureDesign(color, agent: agent)
            designBadge.isHidden = false
        case .board(let color)?:
            boardGlyph.contentTintColor = color
            boardGlyph.isHidden = pairedCanvas != nil   // its chat's strip has the mark
        case nil:
            break
        }
        restyleName()
        updateEmphasis()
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
        for b in [moreButton, closeButton, remoteButton, boardWindowButton, designButton, sidebarButton, filesButton] {
            b.contentTintColor = c.stripCrumb
            b.hoverColor = c.stripHover
        }
        restyleDesignToggle()
        restyleRemote()
        restyleFiles()
        restyleCanvasButtons()
        viewSwitch.applyTheme(c)
        restyleName()
        if hasBranch { restyleBranch() }
        updateEmphasis()
    }

    private func updateEmphasis() {
        // A pair's two strips are one title: one slight shade, a touch off
        // the rest, and neither dimmed for the other half having focus.
        if seamSide != nil {
            layer?.backgroundColor = colors.stripPairShade(of: colors.stripFill).cgColor
            content.alphaValue = 1
            return
        }
        let fill = isFocusedPane ? colors.stripFill : colors.termBg
        layer?.backgroundColor = fill.cgColor
        content.alphaValue = dimsUnfocused && !isFocusedPane && !hovering ? 0.4 : 1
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

    override func mouseEntered(with event: NSEvent) { hovering = true; updateEmphasis() }
    override func mouseExited(with event: NSEvent) { hovering = false; updateEmphasis() }

    // MARK: Layout

    override func layout() {
        super.layout()
        content.frame = bounds
        let width = bounds.width, height = bounds.height
        condensing = PaneStripCondensing(width: width)

        // Controls, right to left: fixed, whatever the crumbs need.
        let y = ((height - Self.controlSize) / 2).rounded()
        var x = width - Self.sidePadding - (seamSide == .trailing ? Self.seamRoom : 0)
        func place(_ button: NSView) {
            x -= Self.controlSize
            button.frame = NSRect(x: x, y: y, width: Self.controlSize, height: Self.controlSize)
            x -= Self.controlGap
        }
        // The window's Files toggle, at its far end.
        if !filesButton.isHidden { place(filesButton); x -= 4 }
        if pairedCanvas != nil { return layoutPairedCanvas(right: x, y: y, height: height) }
        if !closeButton.isHidden { place(closeButton) }
        place(moreButton)
        if !remoteButton.isHidden { place(remoteButton) }
        if !boardWindowButton.isHidden { place(boardWindowButton) }
        x += Self.controlGap
        if !viewSwitch.isHidden {
            x -= 6 + ViewModeSwitch.size.width
            viewSwitch.frame = NSRect(origin: NSPoint(x: x, y: ((height - ViewModeSwitch.size.height) / 2).rounded()),
                                      size: ViewModeSwitch.size)
        }
        // Design, left of Chat | Terminal.
        if !designButton.isHidden {
            x -= 6 + Self.controlSize
            designButton.frame = NSRect(x: x, y: y, width: Self.controlSize, height: Self.controlSize)
        }

        // The traffic lights and the sidebar's toggle, at the window's top-left.
        var leading = Self.sidePadding + (seamSide == .leading ? Self.seamRoom : 0)
        if isWindowLeading {
            sidebarButton.frame = NSRect(x: Self.trafficLightsWidth, y: y, width: Self.controlSize, height: Self.controlSize)
            leading = Self.trafficLightsWidth + Self.controlSize + 6
        }
        // A design's mark, before the name.
        let mark: NSView? = design == nil ? nil : designBadge.isHidden ? boardGlyph as NSView : designBadge as NSView
        if let mark {
            let side: CGFloat = mark === designBadge ? 18 : 15
            mark.frame = NSRect(x: leading + 2, y: ((height - side) / 2).rounded(), width: side, height: side)
            leading += side + 9
        }
        // Runs on this Mac: its chip, before the name (narrow: just the laptop).
        if runsOnMac {
            macCrumb.showsLabel = condensing.branch
            let w = macCrumb.naturalWidth
            macCrumb.frame = NSRect(x: leading, y: ((height - StripCrumb.height) / 2).rounded(), width: w, height: StripCrumb.height)
            leading += w + Self.chipGap
        }
        // The name, then the branch chip while there's room; the chip gives way first.
        let crumbsWidth = max(x - Self.crumbsGap - leading, 0)
        crumbs.frame = NSRect(x: leading, y: 0, width: crumbsWidth, height: height)
        let showsBranch = hasBranch && condensing.branch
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
    }

    /// A paired canvas's half of the title: Hide Canvas and Fullscreen Canvas
    /// at the end, ⋯, then "Canvas · N artboards"; the rest is the strip
    /// (it drags the window). Short of room the buttons drop their words
    /// (their tooltips keep them), then the label goes.
    private func layoutPairedCanvas(right: CGFloat, y: CGFloat, height: CGFloat) {
        for b in [closeButton, boardWindowButton, remoteButton, designButton] { b.frame = .zero }
        viewSwitch.frame = .zero
        let leading = Self.sidePadding + (seamSide == .leading ? Self.seamRoom : 0)
            + (isWindowLeading ? Self.trafficLightsWidth + Self.controlSize + 6 : 0)
        if isWindowLeading {
            sidebarButton.frame = NSRect(x: Self.trafficLightsWidth, y: y, width: Self.controlSize, height: Self.controlSize)
        }
        let buttons = [hideCanvasButton, fullscreenCanvasButton]
        func width(_ b: NSButton) -> CGFloat { b.imagePosition == .imageOnly ? Self.controlSize : (b.fittingSize.width + 14).rounded() }
        let label = min(canvasLabel.fittingSize.width.rounded(.up), 220)
        for b in buttons { b.imagePosition = .imageLeading }
        let worded = buttons.map(width).reduce(0, +) + 2 * Self.controlGap + Self.controlSize
        if right - leading < worded + 12 + label { for b in buttons { b.imagePosition = .imageOnly } }
        var x = right
        for b in buttons {
            let w = width(b)
            x -= w
            b.frame = NSRect(x: x, y: y, width: w, height: Self.controlSize)
            x -= Self.controlGap
        }
        x -= Self.controlSize
        moreButton.frame = NSRect(x: x, y: y, width: Self.controlSize, height: Self.controlSize)
        x -= 8
        let room = x - leading
        canvasLabel.isHidden = room < 50
        let w = min(label, max(room, 0))
        let labelHeight = canvasLabel.fittingSize.height
        canvasLabel.frame = NSRect(x: x - w, y: ((height - labelHeight) / 2).rounded(), width: w, height: labelHeight)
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

    // MARK: Actions

    @objc private func moreClicked() { moreMenu().popUp(below: moreButton) }
    @objc private func closeClicked() { onClose?() }
    @objc private func remoteClicked() { onRemote?(remoteButton) }
    @objc private func boardWindowClicked() { onBoardWindow?() }
    @objc private func designClicked() { onToggleDesign?() }
    @objc private func hideCanvasClicked() { onHideCanvas?() }

    /// Design: the strip's grey until the session is a design; then its
    /// color, held (a faint fill of it) while the board shows.
    private func restyleDesignToggle() {
        let hidden = designToggle == nil
        if designButton.isHidden != hidden { designButton.isHidden = hidden; needsLayout = true }
        switch designToggle {
        case .on(let color, let shown)?:
            designButton.contentTintColor = color
            designButton.restingColor = shown ? color.withAlphaComponent(0.16) : nil
            designButton.toolTip = shown ? "Put the Board Away" : "Show the Board"
            designButton.setAccessibilityValue(shown ? "board shown" : "board put away")
        default:
            designButton.contentTintColor = colors.stripCrumb
            designButton.restingColor = nil
            designButton.toolTip = "Design: Claude draws on a board beside this session"
            designButton.setAccessibilityValue("off")
        }
    }
    @objc private func sidebarClicked() { onToggleSidebar?() }
    @objc private func filesClicked() { onToggleFiles?() }

    /// The Files toggle: tinted while Files shows.
    private func restyleFiles() {
        filesButton.contentTintColor = filesShown ? .controlAccentColor : colors.stripCrumb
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
        if showsBoardButton { add("Open Designer", symbol: "paintpalette") { [weak self] in self?.onShowBoard?() } }
        if showsBoardWindowButton {
            add("Open in Full Screen Window", symbol: "arrow.up.left.and.arrow.down.right") { [weak self] in self?.onBoardWindow?() }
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
        if runsOnMac {
            let item = NSMenuItem("Runs on This Mac", symbol: "laptopcomputer", submenu: macMenuItems())
            item.submenu?.autoenablesItems = false
            menu.addItem(item)
        } else if let access {
            add("Sandbox “\(access.sandbox)”…", symbol: "cube") { [weak self] in
                guard let self else { return }
                self.showSandbox(below: self.moreButton)
            }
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
        add("Split Right", symbol: "rectangle.split.2x1", key: "d") { [weak self] in self?.onSplitRight?() }
        add("Split Down", symbol: "rectangle.split.1x2", key: "d", modifiers: [.command, .shift]) { [weak self] in
            self?.onSplitDown?()
        }
        add("Close Pane", symbol: "xmark", key: "w", modifiers: [.command, .option], enabled: canClose) { [weak self] in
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

private extension NSMenu {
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

    /// Just its icon (and padding).
    var iconOnlyWidth: CGFloat { padding * 2 + (icon != nil ? iconSize : 0) }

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
        /// Drawn at 40 % (an unfocused pane's strip, the pointer elsewhere).
        var dimmed: Bool
        /// The controls' frames in `view`'s coordinates.
        var controlFrames: [NSRect]
        /// The session's Stop / Restart (in ⋯): offered (and enabled), or nil.
        var stopSession: Bool?, restartSession: Bool?
    }

    func debugState(in view: NSView) -> DebugState {
        layoutSubtreeIfNeeded()
        let controls = [viewSwitch, boardWindowButton, remoteButton, moreButton, closeButton, filesButton]
            .filter { !$0.isHidden } as [NSView]
        return DebugState(
            height: bounds.height, condensing: condensing,
            branchShown: !branchCrumb.isHiddenOrHasHiddenAncestor && branchCrumb.frame.maxX <= crumbs.bounds.maxX + 0.5,
            nameShown: !nameCrumb.isHiddenOrHasHiddenAncestor, nameWidth: nameCrumb.isHidden ? 0 : nameCrumb.frame.width,
            viewMode: viewSwitch.isHidden ? nil : viewSwitch.mode,
            remoteShown: !remoteButton.isHidden, closeShown: !closeButton.isHidden, dimmed: content.alphaValue < 1,
            controlFrames: controls.map { $0.convert($0.bounds, to: view) },
            stopSession: stopSession, restartSession: restartSession)
    }

    /// Self-test: ⋯'s items ("" for a separator).
    var debugMoreMenuTitles: [String] { moreMenu().items.map { $0.isSeparatorItem ? "" : $0.title } }
}
#endif

/// A label that's a control: a click runs `onClick` (and doesn't drag the
/// window, as the strip's empty space does).
final class ClickableLabel: NSTextField {
    var onClick: (() -> Void)?
    override var mouseDownCanMoveWindow: Bool { onClick == nil }
    override func mouseDown(with event: NSEvent) {
        guard let onClick else { return super.mouseDown(with: event) }
        onClick()
    }
}
