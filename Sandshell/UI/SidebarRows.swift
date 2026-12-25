import AppKit
import QuartzCore

// The sidebar's rows and chrome pieces (SidebarOutlineController.swift lists
// them). Geometry: rows sit 8 pt in from the list's edges with a 7 pt
// corner; a row pads 6 × 8; child rows (a chat, its apps, forks, subagents)
// hang from a 1 pt rail 17 pt in, which their dots and spinners sit on.
// Design: .sandshell/canvas/sidebar-chat, B4.

enum SidebarMetrics {
    /// The rows' inset from the sidebar's edges.
    static let rowInset: CGFloat = 8
    /// A row's own horizontal padding.
    static let rowPadding: CGFloat = 8
    /// Where the rail runs (from the sidebar's leading edge).
    static let railX: CGFloat = rowInset + 17
    /// How far a child row's fill starts in from a top-level one's: margin + rail + padding.
    static let childIndent: CGFloat = 17 + 1 + 7
    /// A session's chevron, before its badge.
    static let chevronWidth: CGFloat = 16
    static let badgeSide: CGFloat = 20
    static let badgeGap: CGFloat = 9
    static let summaryRowHeight: CGFloat = 24
    /// One of a chat's apps (a canvas, a browser, Files).
    static let appRowHeight: CGFloat = 28
    /// An account's heading, searching several.
    static let headingRowHeight: CGFloat = 30
    static let childRowHeight: CGFloat = 34
}

// MARK: - Row view (fills, rail)

/// Draws a row's fill — where you are, or hovered — and, for child rows, the
/// rail. One row is filled at a time (but for several picked): what else is
/// open is bold instead.
final class SidebarRowView: NSTableRowView {
    var palette: SidebarPalette { didSet { needsDisplay = true } }
    /// Extra leading inset of the fill (a child row's).
    var indent: CGFloat = 0
    /// The rails it hangs from (a fork's rows: their own too), and whether the
    /// last has a mark on it here, which it stops short of.
    var rails: [CGFloat] = []
    var railHasMark = false { didSet { if oldValue != railHasMark { needsDisplay = true } } }
    /// The one you're in.
    var isHere = false { didSet { if oldValue != isHere { needsDisplay = true } } }
    /// A picked session's row; its chat or an app under it is filled instead
    /// while they show.
    var fillsWhenSelected = true { didSet { if oldValue != fillsWhenSelected { needsDisplay = true } } }
    private var tracking: NSTrackingArea?

    init(palette: SidebarPalette) {
        self.palette = palette
        super.init(frame: .zero)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func drawSelection(in dirtyRect: NSRect) {}

    // Hover is read live from the pointer: state kept from enter/exit goes
    // stale across the frequent in-place row updates.
    private var isHovered: Bool {
        guard let window, window.isKeyWindow else { return false }
        return bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
    }

    var fillRect: NSRect {
        let x = SidebarMetrics.rowInset + indent
        return NSRect(x: x, y: 0.5, width: max(0, bounds.width - x - SidebarMetrics.rowInset), height: bounds.height - 1)
    }

    /// The fill drawn now (nil: none) — what a self-test reads.
    var currentFill: NSColor? {
        if isHere || isSelected && fillsWhenSelected { return palette.selectedFill }
        return isHovered ? palette.hoverFill : nil
    }

    override func drawBackground(in dirtyRect: NSRect) {
        palette.rail.setFill()
        for x in rails {
            let gap: CGFloat = railHasMark && x == rails.last ? 16 : 0, part = (bounds.height - gap) / 2
            NSRect(x: x, y: 0, width: 1, height: part).fill()
            NSRect(x: x, y: bounds.height - part, width: 1, height: part).fill()
        }
        guard let fill = currentFill else { return }
        fill.setFill()
        NSBezierPath(roundedRect: fillRect, xRadius: 7, yRadius: 7).fill()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeInActiveApp, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
        needsDisplay = true
    }
    override func mouseEntered(with event: NSEvent) { needsDisplay = true }
    override func mouseExited(with event: NSEvent) { needsDisplay = true }
    override func mouseMoved(with event: NSEvent) { needsDisplay = true }
}

// MARK: - Status glyphs

/// The 7 pt status dot (at 45 % when dimmed).
final class StatusDotView: NSView {
    var color: NSColor = .gray { didSet { needsDisplay = true } }
    var dimmed = false { didSet { needsDisplay = true } }
    override var intrinsicContentSize: NSSize { NSSize(width: 7, height: 7) }
    override func draw(_ dirtyRect: NSRect) {
        color.withAlphaComponent(dimmed ? 0.45 : 1).setFill()
        let side = min(bounds.width, bounds.height, 7)
        NSBezierPath(ovalIn: NSRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)).fill()
    }
}

/// The 10 pt working spinner: a faint ring with a turning arc — the only
/// animated thing in a row. Still under Reduce Motion.
final class StatusSpinnerView: NSView {
    private let track = CAShapeLayer()
    private let arc = CAShapeLayer()
    var color: NSColor = .sessionWorking { didSet { applyColor() } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        for l in [track, arc] {
            l.fillColor = nil
            l.lineWidth = 1.5
            layer?.addSublayer(l)
        }
        arc.lineCap = .round
        applyColor()
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { NSSize(width: 10, height: 10) }

    private func applyColor() {
        track.strokeColor = color.withAlphaComponent(0.3).cgColor
        arc.strokeColor = color.cgColor
    }

    override func layout() {
        super.layout()
        let rect = bounds.insetBy(dx: 0.75, dy: 0.75)
        track.frame = bounds
        arc.frame = bounds
        track.path = CGPath(ellipseIn: rect, transform: nil)
        let path = CGMutablePath()
        path.addArc(center: CGPoint(x: bounds.midX, y: bounds.midY), radius: rect.width / 2,
                    startAngle: .pi / 2, endAngle: 0, clockwise: true)
        arc.path = path
        restart()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        restart()
    }
    override var isHidden: Bool { didSet { restart() } }

    /// Whether it's turning now (self-tests).
    var isAnimating: Bool { arc.animation(forKey: "spin") != nil }

    private func restart() {
        guard window != nil, !isHidden, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            arc.removeAnimation(forKey: "spin")
            return
        }
        guard arc.animation(forKey: "spin") == nil else { return }
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = 0
        spin.toValue = -2 * CGFloat.pi
        spin.duration = 0.9
        spin.repeatCount = .infinity
        arc.add(spin, forKey: "spin")
    }
}

// MARK: - Labels

/// A plan step's mark on the sidebar card, in the sidebar's colours: a
/// filled dot when done, a ring with a dot in it for the step it's on, an
/// empty ring still to do.
final class StepMarkView: NSView {
    private let state: ChatItem.PlanEntry.State
    private let palette: SidebarPalette
    static let side: CGFloat = 9

    init(_ state: ChatItem.PlanEntry.State, palette: SidebarPalette) {
        self.state = state
        self.palette = palette
        super.init(frame: NSRect(x: 0, y: 0, width: Self.side, height: Self.side))
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([widthAnchor.constraint(equalToConstant: Self.side),
                                     heightAnchor.constraint(equalToConstant: Self.side)])
        setAccessibilityElement(false)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let ring = bounds.insetBy(dx: 0.75, dy: 0.75)
        switch state {
        case .completed:
            palette.muted.withAlphaComponent(0.7).setFill()
            NSBezierPath(ovalIn: bounds).fill()
        case .inProgress:
            palette.foreground.setStroke()
            let path = NSBezierPath(ovalIn: ring)
            path.lineWidth = 1.5
            path.stroke()
            palette.foreground.setFill()
            NSBezierPath(ovalIn: bounds.insetBy(dx: 3, dy: 3)).fill()
        case .pending:
            palette.muted.setStroke()
            let path = NSBezierPath(ovalIn: ring)
            path.lineWidth = 1.2
            path.stroke()
        }
    }
}

extension NSTextField {
    /// A one-line label that ellipsizes instead of wrapping — every row text is one.
    static func sidebarLabel(_ font: NSFont) -> NSTextField {
        let label = NSTextField(labelWithString: "")
        label.font = font
        label.translatesAutoresizingMaskIntoConstraints = false
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.usesSingleLineMode = true
        label.cell?.usesSingleLineMode = true
        label.cell?.wraps = false
        label.cell?.truncatesLastVisibleLine = true
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }
}

extension NSFont {
    /// The role's font, italic (the row's first instruction).
    static func italic(_ role: TypeRole) -> NSFont {
        NSFontManager.shared.convert(.role(role), toHaveTrait: .italicFontMask)
    }
}

// MARK: - Accounts and folders

/// What an account's heading says: whose Claude it is, and where it runs.
struct SidebarSection: Equatable {
    /// How its sandbox is.
    enum State: Equatable {
        case running, starting, rebuilding, stopped, failed, notMade

        var title: String {
            switch self {
            case .running: "Running"
            case .starting: "Starting"
            case .rebuilding: "Rebuilding"
            case .stopped: "Stopped"
            case .failed: "Failed"
            case .notMade: "Not created yet"
            }
        }
    }

    let place: AgentPlace
    let account: AccountTitle
    /// Nil on this Mac.
    let state: State?

    static func state(_ phase: ContainerPhase?) -> State {
        switch phase {
        case .running: .running
        case .creating: .starting
        case .rebuilding: .rebuilding
        case .stopped: .stopped
        case .failed: .failed
        case .absent, nil: .notMade
        }
    }

    var placeLine: String { [place.runner.placeTitle, state?.title].compactMap(\.self).joined(separator: " · ") }
    /// A sandbox that's running needs no word for it.
    var shortPlaceLine: String { state == .running ? place.runner.placeTitle : placeLine }
}

/// A line of the sidebar's header that opens a menu: the folder, its account.
class SidebarMenuHeader: NSView {
    var headerMenu: (() -> NSMenu?)?
    fileprivate let chevron = NSImageView()
    fileprivate var palette: SidebarPalette?
    private var tracking: NSTrackingArea?

    fileprivate init(chevron size: CGFloat) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 7
        chevron.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)
        chevron.symbolConfiguration = .init(pointSize: size, weight: .semibold)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// Its pieces, left to right: the first in the folder mark's column, the
    /// second the one that gives way.
    fileprivate func lay(_ mark: NSView, _ name: NSView, _ after: [NSView], vertical: CGFloat) {
        for view in [mark] + after {
            view.setContentHuggingPriority(.required, for: .horizontal)
            view.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        var previous = name
        for view in [mark, name] + after {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            view.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
        }
        for view in after {
            view.leadingAnchor.constraint(equalTo: previous.trailingAnchor, constant: 5).isActive = true
            previous = view
        }
        NSLayoutConstraint.activate([
            mark.centerXAnchor.constraint(equalTo: leadingAnchor, constant: SidebarMetrics.rowPadding + SidebarMetrics.badgeSide / 2),
            name.leadingAnchor.constraint(equalTo: leadingAnchor, constant: SidebarMetrics.rowPadding + SidebarMetrics.badgeSide + SidebarMetrics.badgeGap),
            name.topAnchor.constraint(equalTo: topAnchor, constant: vertical),
            name.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -vertical),
            previous.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
        ])
    }

    fileprivate func popMenu() {
        headerMenu?()?.popUp(positioning: nil, at: NSPoint(x: 0, y: isFlipped ? bounds.maxY + 4 : -4), in: self)
    }

    override func mouseDown(with event: NSEvent) { popMenu() }
    override func menu(for event: NSEvent) -> NSMenu? { headerMenu?() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { layer?.backgroundColor = palette?.hoverFill.cgColor }
    override func mouseExited(with event: NSEvent) { layer?.backgroundColor = nil }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .popUpButton }
    override func accessibilityPerformPress() -> Bool { popMenu(); return true }
    override func accessibilityPerformShowMenu() -> Bool { popMenu(); return true }
}

/// The sidebar's title: the window's folder, its mark and name. A click opens
/// its menu (your other folders); ⌥-click duplicates the window.
final class SidebarFolderHeader: SidebarMenuHeader {
    var onDuplicate: (() -> Void)?
    private let mark = NSImageView()
    private let nameLabel = NSTextField.sidebarLabel(.role(.title))

    init() {
        super.init(chevron: 11)
        lay(mark, nameLabel, [chevron], vertical: 5)
        setAccessibilityIdentifier("sidebar-folder")
    }

    func show(_ name: String, mark image: NSImage, tip: String, palette: SidebarPalette) {
        self.palette = palette
        mark.image = image
        nameLabel.stringValue = name
        nameLabel.textColor = palette.foreground
        chevron.contentTintColor = palette.muted
        toolTip = tip
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.option) { onDuplicate?() } else { popMenu() }
    }
    override func accessibilityLabel() -> String? { "Folder: \(nameLabel.stringValue)" }
}

/// Under the folder, small: the account whose chats are listed, then where it
/// runs as the title strip's chip (a blue Sandbox, an amber This Mac, or the
/// sidebar's own ink where those can't be read; just its icon when narrow). A click anywhere opens its menu (its sandbox, its
/// sign-in, Remove).
final class SidebarAccountHeader: SidebarMenuHeader {
    private(set) var section: SidebarSection?
    private let nameLabel = NSTextField.sidebarLabel(.role(.meta))
    private let boxChip = StripCrumb(symbol: AgentRunner.sandbox.symbolName, role: .meta, padding: 6)
    private let macChip = StripCrumb(symbol: AgentRunner.mac.symbolName, role: .meta, padding: 6)
    private var chip: StripCrumb { section?.place.isMac == true ? macChip : boxChip }
    private var chipWidth: NSLayoutConstraint?
    private static let chipHeight: CGFloat = 20

    init() {
        super.init(chevron: 8)
        for view in [nameLabel, boxChip, macChip, chevron] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            view.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
        }
        macChip.isHidden = true
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        chevron.setContentHuggingPriority(.required, for: .horizontal)
        chevron.setContentCompressionResistancePriority(.required, for: .horizontal)
        var constraints = [
            heightAnchor.constraint(equalToConstant: 26),
            nameLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: SidebarMetrics.rowPadding),
            chevron.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
        ]
        for chip in [boxChip, macChip] {
            constraints += [
                chip.heightAnchor.constraint(equalToConstant: Self.chipHeight),
                chip.leadingAnchor.constraint(greaterThanOrEqualTo: nameLabel.trailingAnchor, constant: 6),
                chip.trailingAnchor.constraint(equalTo: chevron.leadingAnchor, constant: -4),
            ]
        }
        NSLayoutConstraint.activate(constraints)
    }

    func show(_ section: SidebarSection, tip: String?, palette: SidebarPalette) {
        self.section = section
        self.palette = palette
        nameLabel.stringValue = section.account.text
        nameLabel.textColor = section.account.isKnown ? palette.foreground : palette.muted
        chevron.contentTintColor = palette.muted
        boxChip.isHidden = section.place.isMac
        macChip.isHidden = !section.place.isMac
        // Blue or amber where it reads on the folder's color: amber on a brown sidebar doesn't.
        let hue: NSColor = section.place.isMac ? .systemOrange : .systemBlue
        let fill = palette.background.mixed(with: hue, 0.14)
        var reads = false
        NSAppearance(named: palette.isDark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
            reads = hue.contrast(with: fill) >= 4.5
        }
        chip.tint = reads ? hue : palette.foreground
        chip.restingColor = reads ? hue.withAlphaComponent(0.14) : palette.selectedFill
        chip.set(title: section.shortPlaceLine, tip: "")
        toolTip = [section.account.text + " · " + section.placeLine, tip].compactMap(\.self).joined(separator: "\n")
        setAccessibilityIdentifier(section.place.isMac ? "sidebar-mac" : "sidebar-sandbox")
        needsLayout = true
    }

    /// The chip says its word while the name fits beside it, else only its icon.
    override func layout() {
        let chip = self.chip
        chip.showsLabel = true
        let room = bounds.width - SidebarMetrics.rowPadding - 6 - 4 - chevron.intrinsicContentSize.width - 6
        chip.showsLabel = ceil(nameLabel.intrinsicContentSize.width) + chip.naturalWidth <= room
        let width = ceil(chip.naturalWidth)
        if chipWidth?.firstItem !== chip || chipWidth?.constant != width {
            chipWidth?.isActive = false
            chipWidth = chip.widthAnchor.constraint(equalToConstant: width)
            chipWidth?.isActive = true
        }
        super.layout()
    }

    // The chip is part of the line: a click on it opens the account's menu.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, frame.contains(point) else { return nil }
        return self
    }

    override func accessibilityLabel() -> String? { section.map { "\($0.account.text), \($0.placeLine)" } }

    #if DEBUG
    /// Tests: the chip's word as shown (nil: only its icon), and the name's color.
    var debugChipWord: String? { chip.showsLabel && !chip.isHidden ? chip.label.stringValue : nil }
    var debugNameColor: NSColor? { nameLabel.textColor }
    var debugChipColors: (ink: NSColor, fill: NSColor) { (chip.tint, chip.restingColor) }
    #endif
}

/// In a search over several accounts: whose matches follow.
final class SidebarHeadingCellView: NSTableCellView {
    private let label = NSTextField.sidebarLabel(.role(.meta, weight: .semibold))

    init(_ title: String, id: String, palette: SidebarPalette) {
        super.init(frame: .zero)
        label.stringValue = title
        label.textColor = palette.muted
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: SidebarMetrics.rowInset + SidebarMetrics.rowPadding),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(title)
        setAccessibilityIdentifier(id)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
}

// MARK: - Session row

final class SessionCellView: NSTableCellView {
    var sessionID: UUID?
    private weak var owner: SidebarListController?
    private let badge = AgentBadgeView(side: SidebarMetrics.badgeSide, fontSize: 9, radius: 6)
    /// Over the badge: picks its color and icon; a pencil while the pointer's there.
    private let lookButton = BadgeButton()
    private let forkGlyph = NSImageView()
    private let nameLabel = NSTextField.sidebarLabel(.role(.body))
    /// Behind the name while it's renamed: a soft field in the sidebar's own
    /// colours, padded around the text (the field editor's own is black).
    private let renameBackdrop = NSView()
    private let timeLabel = NSTextField.sidebarLabel(.role(.code))
    private let closeButton = NSButton()
    /// It has a board.
    private var isDesign = false
    private let glyphSlot = NSView()
    private var glyphWidth: NSLayoutConstraint!
    private let dot = StatusDotView()
    private let spinner = StatusSpinnerView()
    private let wordLabel = NSTextField.sidebarLabel(.role(.meta, weight: .semibold))
    private let detailLabel = NSTextField.sidebarLabel(.role(.meta))
    /// The card's detail (`SessionRowStatus.Card`): what it asks, the plan's
    /// steps around where it is, what you sent it lately.
    private let askBox = NSView()
    private let askLabel = NSTextField(wrappingLabelWithString: "")
    private let stepsStack = NSStackView()
    private let promptsStack = NSStackView()
    private(set) var card: SessionRowStatus.Card?
    private var cardApplied = false
    private var leading: NSLayoutConstraint!
    private var badgeTop: NSLayoutConstraint!
    private let titleRow = NSStackView(), statusRow = NSStackView()
    /// One line: its name (folded: its status in a word, and its mark).
    private var isOneLine = false
    /// Folds what's under it.
    private let chevron = NSButton()
    /// What else could be beside its chat ("Open…").
    private let openButton = NSButton()
    private var openHeight: NSLayoutConstraint!
    private let foldedLabel = NSTextField.sidebarLabel(.role(.meta))
    private(set) var fold = Fold()

    /// How its name shows, over what's under it.
    struct Fold: Equatable {
        var isFolded = false
        /// Folded: its status in a word or two, and the most pressing mark in it.
        var word = ""
        var mark: SidebarMark?
        /// It's on the desk: bold.
        var isOpen = false
    }
    private var instruction: String?
    private var tracking: NSTrackingArea?
    private var palette: SidebarPalette
    private(set) var status = SessionRowStatus(state: .idle, word: "Not running", detail: nil)
    private var selected = false
    private var live = false
    private var agentName = ""

    init(owner: SidebarListController, palette: SidebarPalette) {
        self.owner = owner
        self.palette = palette
        super.init(frame: .zero)

        forkGlyph.image = NSImage(systemSymbolName: "arrow.triangle.branch", accessibilityDescription: "Fork")
        forkGlyph.symbolConfiguration = .init(pointSize: 11, weight: .semibold)
        forkGlyph.setContentHuggingPriority(.required, for: .horizontal)
        forkGlyph.setContentCompressionResistancePriority(.required, for: .horizontal)
        forkGlyph.isHidden = true

        timeLabel.alignment = .right
        timeLabel.setContentHuggingPriority(.required, for: .horizontal)
        timeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        // The name takes the room; the time sits at the right edge.
        nameLabel.setContentHuggingPriority(.init(1), for: .horizontal)
        foldedLabel.setContentHuggingPriority(.required, for: .horizontal)
        foldedLabel.setContentCompressionResistancePriority(.init(760), for: .horizontal)
        titleRow.setViews([forkGlyph, nameLabel, timeLabel, foldedLabel, closeButton, openButton], in: .leading)
        titleRow.detachesHiddenViews = true
        titleRow.orientation = .horizontal
        titleRow.distribution = .fill
        titleRow.alignment = .centerY
        titleRow.spacing = 8
        titleRow.setCustomSpacing(6, after: forkGlyph)

        renameBackdrop.wantsLayer = true
        renameBackdrop.layer?.cornerRadius = 5
        renameBackdrop.layer?.borderWidth = 1
        renameBackdrop.isHidden = true
        renameBackdrop.translatesAutoresizingMaskIntoConstraints = false

        glyphSlot.translatesAutoresizingMaskIntoConstraints = false
        for v in [dot, spinner] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            glyphSlot.addSubview(v)
        }
        wordLabel.setContentCompressionResistancePriority(.init(760), for: .horizontal)
        wordLabel.setContentHuggingPriority(.required, for: .horizontal)
        detailLabel.setContentCompressionResistancePriority(.init(250), for: .horizontal)
        statusRow.setViews([glyphSlot, wordLabel, detailLabel], in: .leading)
        statusRow.orientation = .horizontal
        statusRow.alignment = .centerY
        statusRow.spacing = 6

        for stack in [stepsStack, promptsStack] {
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 2
            stack.isHidden = true
        }
        askLabel.font = .role(.meta)
        askLabel.maximumNumberOfLines = 2
        askLabel.lineBreakMode = .byTruncatingTail
        askLabel.cell?.truncatesLastVisibleLine = true
        askLabel.translatesAutoresizingMaskIntoConstraints = false
        askBox.wantsLayer = true
        askBox.layer?.cornerRadius = 6
        askBox.addSubview(askLabel)
        askBox.isHidden = true
        NSLayoutConstraint.activate([
            askLabel.leadingAnchor.constraint(equalTo: askBox.leadingAnchor, constant: 7),
            askLabel.trailingAnchor.constraint(equalTo: askBox.trailingAnchor, constant: -7),
            askLabel.topAnchor.constraint(equalTo: askBox.topAnchor, constant: 4),
            askLabel.bottomAnchor.constraint(equalTo: askBox.bottomAnchor, constant: -5),
        ])

        let text = NSStackView(views: [titleRow, statusRow, askBox, stepsStack, promptsStack])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        text.setCustomSpacing(4, after: statusRow)
        text.setCustomSpacing(4, after: askBox)
        text.setCustomSpacing(4, after: stepsStack)
        text.detachesHiddenViews = true
        text.translatesAutoresizingMaskIntoConstraints = false

        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.isBordered = false
        closeButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Close Session")?
            .withSymbolConfiguration(.role(.meta))
        closeButton.imagePosition = .imageOnly
        closeButton.target = self
        closeButton.action = #selector(closeClicked)
        closeButton.isHidden = true
        openButton.translatesAutoresizingMaskIntoConstraints = false
        openHeight = openButton.heightAnchor.constraint(equalToConstant: 16)

        chevron.configureSymbol("chevron.down", label: "Fold", pointSize: 9, weight: .bold, tint: palette.muted,
                                size: NSSize(width: SidebarMetrics.chevronWidth, height: 22),
                                target: self, action: #selector(chevronClicked), id: "session-fold")
        openButton.configureSymbol("plus", label: "Open…", pointSize: TypeRole.meta.symbolPointSize, tint: palette.muted,
                                   target: self, action: #selector(openClicked), id: "session-open")

        lookButton.translatesAutoresizingMaskIntoConstraints = false
        lookButton.isBordered = false
        lookButton.title = ""
        lookButton.imagePosition = .imageOnly
        lookButton.contentTintColor = .white
        lookButton.wantsLayer = true
        lookButton.layer?.cornerRadius = 6
        lookButton.target = self
        lookButton.action = #selector(lookClicked)
        lookButton.toolTip = "Icon and Color…"
        lookButton.setAccessibilityLabel("Icon and Color…")
        lookButton.setAccessibilityIdentifier("session-look")

        addSubview(chevron)
        addSubview(badge)
        addSubview(lookButton)
        addSubview(text)
        leading = badge.leadingAnchor.constraint(equalTo: leadingAnchor)
        glyphWidth = glyphSlot.widthAnchor.constraint(equalToConstant: 7)
        badgeTop = badge.topAnchor.constraint(equalTo: text.topAnchor, constant: 1)
        NSLayoutConstraint.activate([
            leading,
            badgeTop,
            lookButton.leadingAnchor.constraint(equalTo: badge.leadingAnchor),
            lookButton.trailingAnchor.constraint(equalTo: badge.trailingAnchor),
            lookButton.topAnchor.constraint(equalTo: badge.topAnchor),
            lookButton.bottomAnchor.constraint(equalTo: badge.bottomAnchor),
            chevron.trailingAnchor.constraint(equalTo: badge.leadingAnchor, constant: -6),
            chevron.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
            text.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: SidebarMetrics.badgeGap),
            text.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -(SidebarMetrics.rowInset + SidebarMetrics.rowPadding)),
            text.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleRow.widthAnchor.constraint(equalTo: text.widthAnchor),
            statusRow.widthAnchor.constraint(equalTo: text.widthAnchor),
            askBox.widthAnchor.constraint(equalTo: text.widthAnchor),
            stepsStack.widthAnchor.constraint(equalTo: text.widthAnchor),
            promptsStack.widthAnchor.constraint(equalTo: text.widthAnchor),
            glyphWidth,
            glyphSlot.heightAnchor.constraint(equalToConstant: 10),
            dot.centerXAnchor.constraint(equalTo: glyphSlot.centerXAnchor),
            dot.centerYAnchor.constraint(equalTo: glyphSlot.centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 7),
            dot.heightAnchor.constraint(equalToConstant: 7),
            spinner.centerXAnchor.constraint(equalTo: glyphSlot.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: glyphSlot.centerYAnchor),
            spinner.widthAnchor.constraint(equalToConstant: 10),
            spinner.heightAnchor.constraint(equalToConstant: 10),
            closeButton.widthAnchor.constraint(equalToConstant: 16),
            closeButton.heightAnchor.constraint(equalToConstant: 16),
            openButton.widthAnchor.constraint(equalToConstant: 20),
            openHeight,
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.cell)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// Full configure: identity, layout, then the state-driven bits.
    func configure(_ session: Session, name: String, instruction: String?, density: SidebarDensity, nested: Bool,
                   status: SessionRowStatus, time: String?, selected: Bool, live: Bool,
                   card: SessionRowStatus.Card? = nil, fold: Fold = Fold()) {
        if density == .oneLine, !isOneLine {
            isOneLine = true
            statusRow.isHidden = true
            titleRow.insertArrangedSubview(glyphSlot, at: titleRow.arrangedSubviews.firstIndex(of: closeButton) ?? 0)
            // (The + is taller than the name.)
            openHeight.constant = 22
            badgeTop.isActive = false
            badge.centerYAnchor.constraint(equalTo: titleRow.centerYAnchor).isActive = true
        }
        isDesign = session.isDesign
        badge.configure(session.agent, tint: session.badgeTint?.color, icon: session.icon)
        agentName = session.agent.displayName
        leading.constant = SidebarMetrics.rowInset + 1 + SidebarMetrics.chevronWidth + 6 + (nested ? SidebarMetrics.childIndent : 0)
        forkGlyph.isHidden = !nested
        forkGlyph.contentTintColor = palette.muted
        nameLabel.stringValue = name
        self.instruction = instruction
        closeButton.contentTintColor = palette.muted
        update(status: status, time: time, selected: selected, live: live, card: card, fold: fold)
    }

    /// The state-driven bits, in place (no rebuild): glyph, word, detail,
    /// time, the title's weight and colour.
    func update(status: SessionRowStatus, time: String?, selected: Bool, live: Bool,
                card: SessionRowStatus.Card? = nil, fold: Fold = Fold()) {
        self.status = status
        self.fold = fold
        setCard(card)
        self.selected = selected
        self.live = live
        let tone = palette.color(for: status.tone)
        // Folded, it speaks for what's in it too.
        let mark = fold.mark, spins = mark.map { $0 == .working } ?? (status.glyph == .spinner)
        spinner.isHidden = !spins
        dot.isHidden = spins
        // (One line: as wide as the ✕ that takes its place.)
        glyphWidth.constant = isOneLine ? 16 : spins ? 10 : 7
        spinner.color = mark.map { palette.color(for: $0.tone) } ?? tone
        dot.color = spinner.color
        dot.dimmed = mark == nil && status.glyph == .dimDot
        foldedLabel.stringValue = fold.word
        foldedLabel.textColor = tone
        chevron.configureFold(isFolded: fold.isFolded)
        wordLabel.stringValue = status.word
        wordLabel.textColor = tone
        detailLabel.stringValue = status.detail.map { "· \($0)" } ?? ""
        detailLabel.isHidden = status.detail == nil
        detailLabel.textColor = palette.muted
        detailLabel.toolTip = status.detail
        setTime(time)
        applyTitleStyle()
        syncHover()
        // The first instruction is the row's tooltip (no line has it), after
        // what a one-line row's dot means.
        let said = isOneLine ? [[status.word, status.detail, time].compactMap { $0 }.joined(separator: " · ")] : []
        let tip = (said + [instruction.map { "“\($0)”" }].compactMap { $0 }).joined(separator: "\n")
        toolTip = tip.isEmpty ? nil : tip
        setAccessibilityLabel([nameLabel.stringValue, agentName, status.word, status.detail, time, fold.isFolded ? "folded" : nil]
            .compactMap { $0 }.joined(separator: ", "))
    }

    /// The card's detail, in place: the ask's box, the steps, the quotes.
    private func setCard(_ card: SessionRowStatus.Card?) {
        guard card != self.card || !cardApplied else { return }   // the time ticks every second
        cardApplied = true
        self.card = card
        if let ask = card?.ask {
            askLabel.stringValue = ask
            askLabel.textColor = palette.foreground
            askLabel.toolTip = ask
            askBox.layer?.backgroundColor = palette.background.mixed(with: .black, 0.2).cgColor
            askBox.isHidden = false
        } else {
            askBox.isHidden = true
        }
        let steps = card?.steps ?? []
        stepsStack.setViews(steps.map { step in
            let label = NSTextField.sidebarLabel(.role(.meta, weight: step.state == .inProgress ? .semibold : .regular))
            label.stringValue = step.title
            label.toolTip = step.title
            label.textColor = step.state == .inProgress ? palette.foreground : palette.muted
            if step.state == .completed {
                label.attributedStringValue = NSAttributedString(string: step.title, attributes: [
                    .font: NSFont.role(.meta), .foregroundColor: palette.muted.withAlphaComponent(0.7),
                    .strikethroughStyle: NSUnderlineStyle.single.rawValue])
            }
            label.setContentCompressionResistancePriority(.init(250), for: .horizontal)
            let row = NSStackView(views: [StepMarkView(step.state, palette: palette), label])
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 6
            return row
        }, in: .top)
        stepsStack.isHidden = steps.isEmpty
        let prompts = card?.prompts ?? []
        promptsStack.setViews(prompts.enumerated().map { i, prompt in
            let label = NSTextField.sidebarLabel(.italic(.meta))
            label.stringValue = "“\(prompt)”"
            label.toolTip = prompt
            // The newest is brightest.
            label.textColor = i == 0 ? palette.foreground.withAlphaComponent(0.85) : palette.instruction
            label.setContentCompressionResistancePriority(.init(250), for: .horizontal)
            return label
        }, in: .top)
        promptsStack.isHidden = prompts.isEmpty
    }

    /// Its agent is drawing on its board: the mark pulses.
    func setDrawing(_ drawing: Bool) { badge.isPulsing = drawing && isDesign }

    func setTime(_ time: String?) {
        timeLabel.stringValue = time ?? ""
        timeLabel.textColor = palette.color(for: status.timeTone)
    }

    func setSelected(_ selected: Bool) {
        self.selected = selected
        applyTitleStyle()
    }

    private func applyTitleStyle() {
        nameLabel.font = .role(fold.isOpen ? .bodyEmphasis : .body)
        let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        // Not on the desk: dimmed. Not running either: muted, with a faded badge.
        let full = fold.isOpen || selected || contrast
        let running = status.isRunning(live: live)
        nameLabel.textColor = full ? palette.foreground : running ? palette.dimForeground : palette.muted
        badge.alphaValue = running || contrast ? 1 : 0.45
    }

    // MARK: Hover: the close button takes the time's place (one line: the mark's)

    private func syncHover() {
        let pointer = window.flatMap { $0.isKeyWindow ? convert($0.mouseLocationOutsideOfEventStream, from: nil) : nil }
        let hovered = pointer.map(bounds.contains) ?? false
        showsPencil = pointer.map(badge.frame.contains) ?? false
        closeButton.isHidden = !hovered || isRenaming
        timeLabel.isHidden = isOneLine || !closeButton.isHidden
        foldedLabel.isHidden = !isOneLine || !fold.isFolded || fold.word.isEmpty
        if isOneLine { glyphSlot.isHidden = fold.mark == nil || !closeButton.isHidden }
        openButton.isHidden = fold.isFolded
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeInActiveApp, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
        syncHover()
    }
    override func mouseEntered(with event: NSEvent) { syncHover() }
    override func mouseExited(with event: NSEvent) { syncHover() }
    override func mouseMoved(with event: NSEvent) { syncHover() }

    /// The pointer's on the badge: a click picks its look.
    private var showsPencil = false {
        didSet {
            guard showsPencil != oldValue else { return }
            lookButton.image = showsPencil ? NSImage(systemSymbolName: "pencil", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: SidebarMetrics.badgeSide * 0.5, weight: .bold)) : nil
            lookButton.layer?.backgroundColor = showsPencil ? NSColor.black.withAlphaComponent(0.5).cgColor : nil
        }
    }
    @objc private func lookClicked() { if let sessionID { owner?.showLook(of: sessionID) } }
    /// Where the badge is, for what opens under it.
    var badgeRect: NSRect { badge.frame }

    @objc private func closeClicked() { if let sessionID { owner?.closeSessionFromRow(sessionID) } }
    @objc private func chevronClicked() { if let sessionID { owner?.setFolded(!fold.isFolded, of: sessionID) } }
    @objc private func openClicked() { if let sessionID { owner?.showOpenMenu(for: sessionID, below: openButton) } }

    // MARK: Inline rename

    private var renameDone: ((String?) -> Void)?
    private var nameBeforeRename = ""

    /// Its name is being edited.
    var isRenaming: Bool { renameDone != nil && nameLabel.currentEditor() != nil }

    /// Edit the name in place: Return keeps it, Esc puts the old one back.
    /// False when it can't take focus (not on screen): nothing is left editable.
    func beginRenaming(_ done: @escaping (String?) -> Void) -> Bool {
        renameDone = done
        nameBeforeRename = nameLabel.stringValue
        nameLabel.isEditable = true
        nameLabel.isSelectable = true
        nameLabel.delegate = self
        nameLabel.focusRingType = .none   // the backdrop is its frame
        if renameBackdrop.superview == nil, let row = nameLabel.superview {
            row.addSubview(renameBackdrop, positioned: .below, relativeTo: nil)
            NSLayoutConstraint.activate([
                renameBackdrop.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor, constant: -6),
                renameBackdrop.trailingAnchor.constraint(equalTo: nameLabel.trailingAnchor, constant: 4),
                renameBackdrop.topAnchor.constraint(equalTo: nameLabel.topAnchor, constant: -4),
                renameBackdrop.bottomAnchor.constraint(equalTo: nameLabel.bottomAnchor, constant: 4),
            ])
        }
        renameBackdrop.layer?.backgroundColor = palette.background.mixed(with: palette.foreground, 0.14).cgColor
        renameBackdrop.layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.8).cgColor
        renameBackdrop.isHidden = false
        guard window?.makeFirstResponder(nameLabel) == true else {
            renameDone = nil
            nameLabel.isEditable = false
            nameLabel.isSelectable = false
            renameBackdrop.isHidden = true
            return false
        }
        if let editor = nameLabel.currentEditor() as? NSTextView {
            editor.drawsBackground = false
            editor.backgroundColor = .clear
            editor.insertionPointColor = palette.foreground
            editor.textColor = palette.foreground
        }
        nameLabel.currentEditor()?.selectAll(nil)
        syncHover()
        return true
    }

    /// `name` nil: cancelled. Committing it unchanged counts as cancelling (it
    /// would pin the automatic name and add an Undo step).
    private func finishRenaming(_ name: String?) {
        guard let done = renameDone else { return }
        renameDone = nil
        nameLabel.isEditable = false
        nameLabel.isSelectable = false
        renameBackdrop.isHidden = true
        if name == nil { nameLabel.stringValue = nameBeforeRename }
        done(name == nameBeforeRename ? nil : name)
    }

    #if DEBUG
    var debugRenameBackdropShown: Bool { !renameBackdrop.isHidden && renameBackdrop.superview != nil }
    func debugFinishRenaming(_ name: String?) {
        if let name { nameLabel.stringValue = name }
        finishRenaming(name)
    }
    var debugWord: String { wordLabel.stringValue }
    var debugDetail: String { detailLabel.isHidden ? "" : detailLabel.stringValue }
    var debugTime: String { timeLabel.stringValue }
    /// The first instruction, as the row's tooltip.
    var debugInstruction: String? { instruction.map { "“\($0)”" } }
    var debugFoldedWord: String? { foldedLabel.isHidden ? nil : foldedLabel.stringValue }
    var debugIsOneLine: Bool { isOneLine && statusRow.isHidden }
    var debugSteps: [String] { card?.steps.map(\.title) ?? [] }
    var debugPrompts: [String] { card?.prompts ?? [] }
    var debugAsk: String? { askBox.isHidden ? nil : askLabel.stringValue }
    var debugTitleFont: NSFont? { nameLabel.font }
    var debugForkGlyphShown: Bool { !forkGlyph.isHidden }
    var debugSpinning: Bool { !spinner.isHidden && spinner.isAnimating }
    var debugBadgeMinX: CGFloat { badge.frame.minX }
    var debugBadge: AgentBadgeView { badge }
    var debugLookButton: NSButton { lookButton }
    func debugShowPencil() { showsPencil = true }
    var debugBadgeAlpha: CGFloat { badge.alphaValue }
    /// Every label showing, for the no-wrap checks.
    var debugLabels: [NSTextField] {
        [nameLabel, timeLabel, foldedLabel, wordLabel, detailLabel].filter { !$0.isHiddenOrHasHiddenAncestor && !$0.stringValue.isEmpty }
    }
    #endif
}

private extension NSButton {
    /// A session's chevron, as it is now.
    func configureFold(isFolded: Bool) {
        let label = isFolded ? "Unfold" : "Fold"
        guard toolTip != label || image == nil else { return }
        image = NSImage(systemSymbolName: isFolded ? "chevron.right" : "chevron.down", accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: 9, weight: .bold))
        toolTip = label
        setAccessibilityLabel(label)
    }
}

extension SessionCellView: NSTextFieldDelegate {
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        finishRenaming(nil)
        return true
    }

    func controlTextDidEndEditing(_ obj: Notification) { finishRenaming(nameLabel.stringValue) }
}

// MARK: - Subagents row

/// What a session's one subagents row sums up.
struct SubagentSummary: Equatable {
    var subagents = 0
    var workflows = 0
    /// Subagents and workflows running now.
    var running = 0
    /// Background shells and monitors running now.
    var background = 0

    var isEmpty: Bool { subagents == 0 && workflows == 0 && background == 0 }
    /// There are rows to show under it (else it opens Background Tasks).
    var hasChildRows: Bool { subagents + workflows > 0 }

    /// "4 subagents", "1 workflow", "2 background" — the leading, muted part.
    var title: String {
        var parts: [String] = []
        if subagents > 0 { parts.append("\(subagents) subagent\(subagents == 1 ? "" : "s")") }
        if workflows > 0 { parts.append("\(workflows) workflow\(workflows == 1 ? "" : "s")") }
        if background > 0 { parts.append("\(background) background") }
        return parts.joined(separator: " · ")
    }

    /// "2 running", in the working colour (nil when none).
    var runningText: String? { running > 0 ? "\(running) running" : nil }

    init(subagents: [SubagentInfo], workflows: [WorkflowRun], tasks: [BackgroundTask]) {
        self.subagents = subagents.count
        self.workflows = workflows.count
        background = tasks.count { $0.isRunning && ($0.kind == .shell || $0.kind == .monitor) }
        running = background + subagents.count(where: \.isRunning) + workflows.count { run in
            tasks.first { $0.runID == run.id }.map(\.isRunning) ?? !run.agentsSettled
        }
    }

    /// A subagent row hides itself once really done: its transcript says its
    /// turn ended. Failed, and stopped (only gone quiet — a guess), stay.
    static func hides(_ subagent: SubagentInfo) -> Bool { subagent.state == .done }

    /// A workflow row hides itself once nothing of the run is running and
    /// every agent of it is done (one that failed keeps it).
    static func hides(_ run: WorkflowRun, tasks: [BackgroundTask]) -> Bool {
        let running = tasks.first { $0.runID == run.id }.map(\.isRunning) ?? !run.agentsSettled
        return !running && !run.agents.isEmpty && run.agents.allSatisfy { $0.state == .done }
    }

    init(subagents: Int = 0, workflows: Int = 0, running: Int = 0, background: Int = 0) {
        (self.subagents, self.workflows, self.running, self.background) = (subagents, workflows, running, background)
    }
}

/// A chat, or one of its apps, as its row says it: what it is, whether it's on
/// the desk and where, and whether it changed or is being worked on.
struct SidebarApp: Equatable {
    enum Kind: Equatable {
        /// The chat itself; `terminal`: shown as one.
        case chat(terminal: Bool)
        case canvas, browser, files
        /// "Show 4 more canvases" (0: "Show fewer").
        case moreCanvases(Int)
    }

    let kind: Kind
    let title: String
    /// More about it, in its tooltip ("10 options", "localhost:3000").
    var detail = ""
    var tint: NSColor?
    var isOpen = false
    /// The one you're in.
    var isHere = false
    /// The agent using it now ("Claude").
    var user: String?
    /// On the line beside it.
    var mark: SidebarMark?
    /// At its end: when it changed ("4m"), the chat's status ("Working · 3/6").
    var note = ""
    var noteTone: SessionRowStatus.Tone = .muted
    /// Where it is on the desk, as a share of it from the top left.
    var position: CGRect?
    /// Others in its chat have maps: it keeps their place, so the notes line up.
    var keepsMapPlace = false

    /// It can be shown beside the chat, and put away.
    var isApp: Bool { [.canvas, .browser, .files].contains(kind) }

    var symbol: String {
        switch kind {
        case .chat(let terminal): terminal ? "terminal" : "bubble.left"
        case .canvas: "paintpalette"
        case .browser: "globe"
        case .files: "doc.text"
        case .moreCanvases: "ellipsis"
        }
    }

    var tip: String? {
        guard isApp else { return nil }
        let name = [title, detail].filter { !$0.isEmpty }.joined(separator: ": ")
        let used = user.map { "\n\($0) is using it" } ?? (mark == .new ? "\nChanged since you last went to it" : "")
        let click = kind == .files ? (isOpen ? "Click to hide it" : "Click to show it")
            : isOpen ? "Click to go to it; ⌥-click to show only this one" : "Click to show it beside the chat; ⌥-click to show only this one"
        return name + used + "\n" + click
    }

    var id: String {
        switch kind {
        case .chat: "session-chat"
        case .canvas: "session-canvas"
        case .browser: "session-browser"
        case .files: "session-files"
        case .moreCanvases: "session-more-canvases"
        }
    }

    /// What VoiceOver says of its mark.
    var markText: String? {
        switch mark {
        case .new: "changed"
        case .working: user == nil ? "working" : nil   // (its user is named)
        case .needsYou: "needs you"
        case .stopped, nil: nil
        }
    }

    init(kind: Kind, title: String) { (self.kind, self.title) = (kind, title) }

    init(_ canvas: CanvasSummary, tint: NSColor?, isOpen: Bool, user: String?, position: CGRect?) {
        self.init(kind: .canvas, title: canvas.title)
        let chosen = canvas.chosen.map { ", chose \($0)" } ?? "", when = canvas.updated.map { ", changed \(Format.ago($0))" } ?? ""
        let count = canvas.pages > 1 ? "\(canvas.pages) pages" : "\(canvas.options) option\(canvas.options == 1 ? "" : "s")"
        detail = "\(count)\(chosen)\(when)"
        (self.tint, self.isOpen, self.user, self.position) = (tint, isOpen, user, position)
    }

    init(_ browser: BrowserSummary, isOpen: Bool, user: String?, position: CGRect?) {
        self.init(kind: .browser, title: browser.title)
        detail = browser.address == browser.title ? "" : browser.address
        (self.isOpen, self.user, self.position) = (isOpen, user, position)
    }

    static func more(_ hidden: Int) -> SidebarApp {
        .init(kind: .moreCanvases(hidden), title: hidden > 0 ? "\(hidden) more canvas\(hidden == 1 ? "" : "es")" : "Fewer canvases")
    }
}

/// `●  ◍ localhost:5173   2m ▣`: a chat, or one of its apps, under its
/// session's name. Bold while it's open; on the line, a dot when it changed
/// and a spinner while the agent is on it. A click shows it, or goes to it
/// (the table's, `rowClicked`); an app's ✕, on hover, puts it away.
final class SidebarAppCellView: NSTableCellView {
    private let glyph = NSImageView()
    private let titleLabel = NSTextField.sidebarLabel(.role(.body))
    private let noteLabel = NSTextField.sidebarLabel(.role(.meta))
    private let dot = StatusDotView()
    private let spinner = StatusSpinnerView()
    /// Where it is on the desk; a click has the layouts.
    private let map = NSButton()
    private let closeButton = NSButton()
    private let palette: SidebarPalette
    private var tracking: NSTrackingArea?
    private(set) var app: SidebarApp
    var onClose: (() -> Void)?
    var onOpen: (() -> Void)?
    var onLayout: ((NSView) -> Void)?

    /// `nested`: how much further in it is than a top-level session's (a fork's).
    init(_ app: SidebarApp, nested: CGFloat = 0, palette: SidebarPalette) {
        self.app = app
        self.palette = palette
        super.init(frame: .zero)
        glyph.symbolConfiguration = .init(pointSize: 12, weight: .regular)
        titleLabel.setContentCompressionResistancePriority(.init(250), for: .horizontal)
        titleLabel.setContentHuggingPriority(.init(1), for: .horizontal)
        noteLabel.setContentHuggingPriority(.required, for: .horizontal)
        noteLabel.setContentCompressionResistancePriority(.init(760), for: .horizontal)
        map.isBordered = false
        map.contentTintColor = palette.muted
        map.imagePosition = .imageOnly
        map.refusesFirstResponder = true
        map.target = self
        map.action = #selector(mapClicked)
        closeButton.isBordered = false
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 9, weight: .bold))
        closeButton.contentTintColor = palette.muted
        closeButton.imagePosition = .imageOnly
        closeButton.refusesFirstResponder = true
        closeButton.target = self
        closeButton.action = #selector(closeClicked)
        closeButton.isHidden = true
        let stack = NSStackView(views: [glyph, titleLabel, closeButton, noteLabel, map])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        for view in [stack, dot, spinner] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        let line = SidebarMetrics.railX + 0.5 + nested
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor,
                                           constant: SidebarMetrics.rowInset + SidebarMetrics.childIndent + SidebarMetrics.rowPadding + nested),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -(SidebarMetrics.rowInset + SidebarMetrics.rowPadding)),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            glyph.widthAnchor.constraint(equalToConstant: 16),
            map.widthAnchor.constraint(equalToConstant: DeskMap.placeSize.width),
            map.heightAnchor.constraint(equalToConstant: 20),
            closeButton.widthAnchor.constraint(equalToConstant: 18),
            closeButton.heightAnchor.constraint(equalToConstant: 18),
            dot.centerXAnchor.constraint(equalTo: leadingAnchor, constant: line),
            dot.centerYAnchor.constraint(equalTo: centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 7),
            dot.heightAnchor.constraint(equalToConstant: 7),
            spinner.centerXAnchor.constraint(equalTo: leadingAnchor, constant: line),
            spinner.centerYAnchor.constraint(equalTo: centerYAnchor),
            spinner.widthAnchor.constraint(equalToConstant: 10),
            spinner.heightAnchor.constraint(equalToConstant: 10),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        show(app)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// Its row as it is now, in place.
    func show(_ app: SidebarApp) {
        self.app = app
        glyph.image = NSImage(systemSymbolName: app.symbol, accessibilityDescription: nil)
        glyph.contentTintColor = app.isOpen ? app.tint ?? palette.foreground : palette.muted
        titleLabel.stringValue = app.title
        titleLabel.font = .role(app.isOpen ? .bodyEmphasis : .body)
        titleLabel.textColor = app.isOpen ? palette.foreground : palette.muted
        noteLabel.stringValue = app.note
        noteLabel.textColor = palette.color(for: app.noteTone)
        noteLabel.isHidden = app.note.isEmpty
        spinner.isHidden = app.mark != .working
        dot.isHidden = app.mark == nil || app.mark == .working
        if let mark = app.mark {
            dot.color = palette.color(for: mark.tone)
            spinner.color = palette.color(for: mark.tone)
        }
        map.image = app.position.map(DeskMap.place)
        map.isHidden = app.position == nil && !app.keepsMapPlace
        map.isEnabled = app.position != nil
        map.toolTip = app.position == nil ? nil : "Layout"
        map.setAccessibilityLabel("Layout")
        toolTip = app.tip
        closeButton.toolTip = "Put “\(app.title)” away"
        closeButton.setAccessibilityLabel("Put \(app.title) away")
        setAccessibilityLabel([app.title, app.detail, app.note, app.isOpen && app.isApp ? "beside the chat" : nil, app.markText,
                               app.user.map { "\($0) is using it" }]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", "))
        setAccessibilityIdentifier(app.id)
        syncHover()
    }

    private func syncHover() {
        let hovered = window.map { $0.isKeyWindow && bounds.contains(convert($0.mouseLocationOutsideOfEventStream, from: nil)) } ?? false
        closeButton.isHidden = !hovered || !app.isOpen || !app.isApp
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
        syncHover()
    }
    override func mouseEntered(with event: NSEvent) { syncHover() }
    override func mouseExited(with event: NSEvent) { syncHover() }

    @objc private func closeClicked() { onClose?() }
    @objc private func mapClicked() { onLayout?(map) }
    override func accessibilityPerformPress() -> Bool { onOpen?(); return onOpen != nil }
    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        guard app.isOpen, app.isApp else { return nil }
        return [NSAccessibilityCustomAction(name: "Put Away") { [weak self] in self?.onClose?(); return true },
                NSAccessibilityCustomAction(name: "Layout") { [weak self] in self?.mapClicked(); return true }]
    }

    #if DEBUG
    var debugText: String { [titleLabel.stringValue, noteLabel.isHidden ? nil : noteLabel.stringValue].compactMap { $0 }.joined(separator: "  ") }
    var debugIsBold: Bool { titleLabel.font?.fontDescriptor.symbolicTraits.contains(.bold) == true }
    var debugMarks: (dot: Bool, spinner: Bool) { (!dot.isHidden, !spinner.isHidden) }
    /// The middle of its mark, in its row.
    var debugMarkX: CGFloat? { superview.map { convert(NSPoint(x: dot.frame.midX, y: 0), to: $0).x } }
    func debugClose() { closeClicked() }
    #endif
}

/// A little map of the desk: an app's part of it filled, or a layout's cards.
enum DeskMap {
    static let size = NSSize(width: 16, height: 12)
    /// The sidebar's, a little bigger: a small part still reads.
    static let placeSize = NSSize(width: 22, height: 15)

    /// Just where one thing is: its part of the desk, never too thin to see,
    /// flush with the edges it's at. Faint: it's there when you look for it.
    static func place(_ part: CGRect) -> NSImage {
        let image = NSImage(size: placeSize, flipped: true) { bounds in
            let outline = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 3.5, yRadius: 3.5)
            outline.lineWidth = 1
            NSColor.black.withAlphaComponent(0.35).setStroke()
            outline.stroke()
            NSBezierPath(roundedRect: bounds, xRadius: 4, yRadius: 4).addClip()
            // Over the outline, not on top of it: two faint inks would show a seam.
            NSGraphicsContext.current?.compositingOperation = .copy
            NSColor.black.withAlphaComponent(0.5).setFill()
            NSBezierPath(roundedRect: frame(of: part, in: bounds), xRadius: 2, yRadius: 2).fill()
            return true
        }
        image.isTemplate = true
        return image
    }

    /// `part` in the map. (The cards' margins, a few points on the desk, would
    /// show as a gap.)
    static func frame(of part: CGRect, in bounds: CGRect) -> CGRect {
        func span(_ low: CGFloat, _ high: CGFloat, _ length: CGFloat) -> (CGFloat, CGFloat) {
            let start = low < 0.05 ? 0 : low * length, end = high > 0.95 ? length : high * length
            let size = min(length, max(5, end - start))
            return (min(start, length - size), size)
        }
        let (x, width) = span(part.minX, part.maxX, bounds.width), (y, height) = span(part.minY, part.maxY, bounds.height)
        return CGRect(x: bounds.minX + x, y: bounds.minY + y, width: width, height: height)
    }

    /// `frames` on the desk (0–1, from the top left); `filled`: which one is solid.
    static func image(of frames: [CGRect], filled: Int?) -> NSImage {
        let image = NSImage(size: size, flipped: true) { bounds in
            let edge = bounds.insetBy(dx: 0.7, dy: 0.7), outline = NSBezierPath(roundedRect: edge, xRadius: 2, yRadius: 2)
            outline.lineWidth = 1.3
            NSGraphicsContext.saveGraphicsState()
            outline.addClip()
            NSColor.black.set()
            for (i, part) in frames.enumerated() {
                let r = NSRect(x: edge.minX + edge.width * part.minX, y: edge.minY + edge.height * part.minY,
                               width: max(2, edge.width * part.width), height: max(2, edge.height * part.height))
                if i == filled { r.fill(); continue }
                // Its inner edges: the outer ones are the desk's.
                if part.minX > 0.01 { NSRect(x: r.minX - 0.5, y: r.minY, width: 1, height: r.height).fill() }
                if part.minY > 0.01 { NSRect(x: r.minX, y: r.minY - 0.5, width: r.width, height: 1).fill() }
            }
            NSGraphicsContext.restoreGraphicsState()
            outline.stroke()
            return true
        }
        image.isTemplate = true
        return image
    }
}

/// `▸ 4 subagents  ◌ 2 running`: one row under a session for all its
/// subagents, workflows and background tasks; a click shows or hides them.
final class SubagentSummaryCellView: NSTableCellView {
    private let chevron = NSImageView()
    private let titleLabel = NSTextField.sidebarLabel(.role(.meta))
    private let spinner = StatusSpinnerView()
    private let runningLabel = NSTextField.sidebarLabel(.role(.meta))

    init(_ summary: SubagentSummary, expanded: Bool, nested: CGFloat = 0, palette: SidebarPalette) {
        super.init(frame: .zero)
        chevron.image = NSImage(systemSymbolName: expanded ? "chevron.down" : "chevron.right", accessibilityDescription: nil)
        chevron.symbolConfiguration = .init(pointSize: 11, weight: .semibold)
        chevron.contentTintColor = palette.muted
        chevron.setContentHuggingPriority(.required, for: .horizontal)
        titleLabel.stringValue = summary.title
        titleLabel.textColor = palette.muted
        titleLabel.setContentCompressionResistancePriority(.init(260), for: .horizontal)
        runningLabel.stringValue = summary.runningText ?? ""
        runningLabel.textColor = palette.color(for: .working)
        runningLabel.isHidden = summary.runningText == nil
        runningLabel.setContentCompressionResistancePriority(.init(250), for: .horizontal)
        spinner.color = palette.color(for: .working)
        spinner.isHidden = summary.running == 0
        spinner.translatesAutoresizingMaskIntoConstraints = false
        let stack = NSStackView(views: [chevron, titleLabel, spinner, runningLabel])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.setCustomSpacing(10, after: titleLabel)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor,
                                           constant: SidebarMetrics.rowInset + SidebarMetrics.childIndent + SidebarMetrics.rowPadding + nested),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -(SidebarMetrics.rowInset + SidebarMetrics.rowPadding)),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            spinner.widthAnchor.constraint(equalToConstant: 10),
            spinner.heightAnchor.constraint(equalToConstant: 10),
        ])
        let words = [summary.title, summary.runningText].compactMap { $0 }.joined(separator: ", ")
        toolTip = summary.hasChildRows ? "\(expanded ? "Hide" : "Show") \(words)" : "Show background tasks"
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(words)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    #if DEBUG
    var debugText: String { [titleLabel.stringValue, runningLabel.isHidden ? nil : runningLabel.stringValue].compactMap { $0 }.joined(separator: "  ") }
    var debugLabels: [NSTextField] { [titleLabel, runningLabel].filter { !$0.isHidden && !$0.stringValue.isEmpty } }
    #endif
}

// MARK: - Subagent / workflow rows

/// A subagent (or workflow) under its session, on the rail: what it's doing, its state.
final class SubagentCellView: NSTableCellView {
    convenience init(_ info: SubagentInfo, nested: CGFloat = 0, palette: SidebarPalette) {
        let state = switch info.state {
        case .running: "Working"
        case .done: Format.ago(info.lastWrite)
        case .failed: "Failed"
        case .stopped: "Stopped"
        }
        self.init(title: info.title, subtitle: [info.agentType, state].compactMap { $0 }.joined(separator: " · "),
                  running: info.isRunning, failed: info.state == .failed, nested: nested, palette: palette,
                  accessibility: "Subagent: \(info.title), \(state)")
    }

    /// A workflow under its session: its name, and where it's got to.
    convenience init(workflow run: WorkflowRun, task: BackgroundTask?, nested: CGFloat = 0, palette: SidebarPalette) {
        let running = task.map(\.isRunning) ?? !run.agentsSettled
        var parts = ["Workflow"]
        if running, let phase = run.phases.last(where: { run.progress(of: $0).total > 0 }) {
            let p = run.progress(of: phase)
            parts.append("\(phase.title) \(p.done)/\(p.total)")
        } else if let last = run.lastWrite {
            parts.append(task?.state == .failed ? "Failed" : Format.ago(last))
        }
        parts.append("\(run.agents.count) agents")
        self.init(title: run.name, subtitle: parts.joined(separator: " · "), running: running,
                  failed: task?.state == .failed, nested: nested, palette: palette,
                  accessibility: "Workflow: \(run.name), \(parts.dropFirst().joined(separator: ", "))",
                  symbol: "point.3.connected.trianglepath.dotted")
        toolTip = run.summary ?? run.name
    }

    init(title: String, subtitle: String, running: Bool, failed: Bool, nested: CGFloat = 0, palette: SidebarPalette,
         accessibility: String, symbol: String? = nil) {
        super.init(frame: .zero)
        let titleLabel = NSTextField.sidebarLabel(.role(.body))
        titleLabel.stringValue = title
        titleLabel.textColor = running ? palette.foreground : palette.dimForeground
        let sub = NSTextField.sidebarLabel(.role(.meta))
        sub.stringValue = subtitle
        sub.textColor = palette.muted
        let tone = running ? palette.color(for: .working) : failed ? palette.color(for: .error) : palette.muted
        let mark: NSView
        if let symbol {
            let image = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
            image.symbolConfiguration = .role(.meta, weight: .semibold)
            image.contentTintColor = tone
            mark = image
        } else if running {
            let spinner = StatusSpinnerView()
            spinner.color = tone
            mark = spinner
        } else {
            let dot = StatusDotView()
            dot.color = tone
            dot.dimmed = !failed
            mark = dot
        }
        let text = NSStackView(views: [titleLabel, sub])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1
        for v in [mark, text] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        let markSize: CGFloat = symbol == nil ? (running ? 10 : 7) : 12
        let left = SidebarMetrics.rowInset + SidebarMetrics.childIndent + SidebarMetrics.rowPadding + nested
        NSLayoutConstraint.activate([
            mark.centerXAnchor.constraint(equalTo: leadingAnchor, constant: left + 5),
            mark.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            mark.widthAnchor.constraint(equalToConstant: markSize),
            mark.heightAnchor.constraint(equalToConstant: markSize),
            text.leadingAnchor.constraint(equalTo: leadingAnchor, constant: left + 16),
            text.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -(SidebarMetrics.rowInset + SidebarMetrics.rowPadding)),
            titleLabel.widthAnchor.constraint(equalTo: text.widthAnchor),
            sub.widthAnchor.constraint(equalTo: text.widthAnchor),
            text.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.row)
        setAccessibilityLabel(accessibility)
        toolTip = title
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
}

// MARK: - Header pieces

/// A borderless icon button with a resting fill (the header's +).
final class SidebarIconButton: NSControl {
    private let imageView = NSImageView()

    var contentTintColor: NSColor = .labelColor {
        didSet { imageView.contentTintColor = contentTintColor }
    }
    var restingBackgroundColor: NSColor = .clear {
        didSet { if !hovering { layer?.backgroundColor = restingBackgroundColor.cgColor } }
    }
    var hoverBackgroundColor: NSColor = .clear {
        didSet { if hovering { layer?.backgroundColor = hoverBackgroundColor.cgColor } }
    }
    private var hovering = false

    init(symbolName: String, configuration: NSImage.SymbolConfiguration, accessibilityDescription: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.masksToBounds = true
        setAccessibilityElement(true)   // a custom NSControl isn't one by default
        setAccessibilityRole(.button)
        setAccessibilityLabel(accessibilityDescription)
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: accessibilityDescription)?
            .withSymbolConfiguration(configuration)
        imageView.image?.isTemplate = true
        imageView.imageScaling = .scaleNone
        imageView.contentTintColor = contentTintColor
        addSubview(imageView)
        NSLayoutConstraint.activate([
            imageView.centerXAnchor.constraint(equalTo: centerXAnchor),
            imageView.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// Only our own area: AppKit keeps the tooltip's among `trackingAreas` too.
    private var hoverArea: NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }
    override func mouseEntered(with event: NSEvent) {
        hovering = true
        layer?.backgroundColor = hoverBackgroundColor.cgColor
    }
    override func mouseExited(with event: NSEvent) {
        hovering = false
        layer?.backgroundColor = restingBackgroundColor.cgColor
    }
    override func mouseDown(with event: NSEvent) { sendAction(action, to: target) }
    /// In a title bar too, a press is the button's.
    override var mouseDownCanMoveWindow: Bool { false }
    override func accessibilityPerformPress() -> Bool { sendAction(action, to: target) }
}

/// The search field: a magnifier, the field, and the shortcut that focuses
/// it. Built from a borderless text field so its padding and centering are ours.
final class SidebarSearchField: NSView {
    let field = NSTextField()
    private let icon = NSImageView()
    private let hint = NSTextField.sidebarLabel(.role(.code))
    var onChange: ((String) -> Void)?
    /// ↓ / Return from the field: into the list.
    var onMoveDown: (() -> Void)?

    init(shortcutHint: String?) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8

        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
        icon.symbolConfiguration = .role(.meta, weight: .medium)
        icon.setContentHuggingPriority(.required, for: .horizontal)

        field.translatesAutoresizingMaskIntoConstraints = false
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .role(.body)
        field.lineBreakMode = .byTruncatingTail
        field.usesSingleLineMode = true
        field.cell?.usesSingleLineMode = true
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.delegate = self
        field.setAccessibilityLabel("Search sessions")
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        hint.stringValue = shortcutHint ?? ""
        hint.isHidden = shortcutHint == nil
        hint.setContentHuggingPriority(.required, for: .horizontal)
        hint.setContentCompressionResistancePriority(.required, for: .horizontal)
        hint.setAccessibilityElement(false)

        for v in [icon, field, hint] as [NSView] { addSubview(v) }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 30),
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 11),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            field.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            field.trailingAnchor.constraint(equalTo: hint.leadingAnchor, constant: -6),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
            hint.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -11),
            hint.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func mouseDown(with event: NSEvent) { focus() }

    func focus() { window?.makeFirstResponder(field) }

    /// Empty it: every session shows again.
    func clear() {
        field.stringValue = ""
        textChanged()
    }

    fileprivate func textChanged() {
        if !hint.stringValue.isEmpty { hint.isHidden = !field.stringValue.isEmpty }
        onChange?(field.stringValue)
    }

    var hintText: String? { hint.isHidden ? nil : hint.stringValue }

    #if DEBUG
    /// As if typed (one keystroke's change).
    func debugSetText(_ text: String) {
        field.stringValue = text
        textChanged()
    }
    #endif

    func style(_ p: SidebarPalette) {
        layer?.backgroundColor = p.searchFill.cgColor
        icon.contentTintColor = p.muted
        hint.textColor = p.hint
        field.textColor = p.foreground
        field.placeholderAttributedString = NSAttributedString(
            string: "Search", attributes: [.foregroundColor: p.muted, .font: NSFont.role(.body)])
    }
}

extension SidebarSearchField: NSTextFieldDelegate {
    func controlTextDidChange(_ obj: Notification) { textChanged() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.cancelOperation(_:)):
            if field.stringValue.isEmpty { onMoveDown?() } else { clear() }
            return true
        case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.insertNewline(_:)):
            onMoveDown?()
            return true
        default: return false
        }
    }
}

/// A button exactly as big as it's laid out: a borderless one with an image is
/// 2 pt taller each way, so its shade stuck out of the badge.
private final class BadgeButton: NSButton {
    override func alignmentRect(forFrame frame: NSRect) -> NSRect { frame }
    override func frame(forAlignmentRect alignmentRect: NSRect) -> NSRect { alignmentRect }
}
