import AppKit
import Combine
import QuartzCore
import SwiftUI

// The desk (the cards' ground, and the light behind the one Claude is using)
// and the account rail. (Named for the title bar's views it had before; a new
// file needs `xcodegen generate` on the Mac.)

extension WorkspaceController {
    /// The window's colors, from this folder's sidebar color.
    var desk: DeskColors { .of(sidebarHex: rootProfile.sidebarHex, dark: theme.colors.isDark,
                                      staysDark: theme.sidebarStaysDark) }
}

extension DeskColors {
    /// The last ones made: they're asked for at every step of a drag.
    @MainActor private static var made: [String: DeskColors] = [:]
    @MainActor static func of(sidebarHex: String, dark: Bool, staysDark: Bool) -> DeskColors {
        let darkSidebar = !dark && staysDark
        let key = "\(sidebarHex)/\(dark)/\(darkSidebar)"
        if let kept = made[key] { return kept }
        if made.count > 20 { made = [:] }   // (picking a color goes through many)
        let colors = dark ? DeskColors(sidebarHex: sidebarHex, dark: true) : .light(sidebarHex: sidebarHex, darkSidebar: darkSidebar)
        made[key] = colors
        return colors
    }
}

/// The desk: one ground behind everything in the window — the sidebar's color
/// fading out to the right, the cards' soft edges, and a faint light behind
/// the card an agent is using. Only ever one: pieces of it painted by each
/// part of the window cut each other's shadows off at their seams. The cards
/// themselves (the panes, Files) are views over it.
@MainActor
final class DeskGround {
    struct Card: Equatable {
        let id: ObjectIdentifier
        var frame: NSRect
        /// An agent is using it now.
        var inUse = false
    }
    /// Whose cards: each is told of separately.
    enum Source { case panes, files }

    let layer = CALayer()
    var colors: DeskColors? { didSet { if colors != oldValue { restyle() } } }
    private var shown: [Source: [Card]] = [:]
    private var cards: [Card] { shown.values.flatMap { $0 } }

    /// The sidebar's color, up to where the fade starts.
    private let side = CALayer()
    private let fade = CAGradientLayer()
    private var lights: [ObjectIdentifier: CALayer] = [:]
    private var shadows: [ObjectIdentifier: CALayer] = [:]

    init() {
        layer.zPosition = -1   // behind its view's subviews
        layer.masksToBounds = true
        fade.startPoint = CGPoint(x: 0, y: 0.5)
        fade.endPoint = CGPoint(x: 1, y: 0.5)
        layer.addSublayer(side)
        layer.addSublayer(fade)
    }

    /// How far the color takes to fade out over a desk this wide: the same
    /// everywhere, but in full screen it's black by the gap at the desk's edge.
    nonisolated static func fadeWidth(desk: CGFloat, toBlack: Bool) -> CGFloat {
        toBlack ? min(DeskColors.endAt, max(1, desk - DeskView.gap)) : DeskColors.endAt
    }
    private var place = (bounds: NSRect.zero, start: CGFloat(0))

    /// It fills `bounds`; the color starts to fade at `start` (the sidebar's edge).
    func layout(in bounds: NSRect, from start: CGFloat) {
        place = (bounds, start)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // (Its own coordinates are the view's, wherever it starts: the cards' are.)
        if layer.frame != bounds { layer.frame = bounds }
        if layer.bounds.origin != bounds.origin { layer.bounds.origin = bounds.origin }
        let width = Self.fadeWidth(desk: bounds.maxX - start, toBlack: colors?.fadesToBlack == true)
        let frame = NSRect(x: start, y: bounds.minY, width: width, height: bounds.height)
        if fade.frame != frame { fade.frame = frame }
        side.frame = NSRect(x: 0, y: bounds.minY, width: start, height: bounds.height)
        CATransaction.commit()
    }

    func show(_ now: [Card], of source: Source = .panes) {
        guard now != shown[source] ?? [] else { return }
        let before = Dictionary(uniqueKeysWithValues: cards.map { ($0.id, $0) })
        shown[source] = now
        for card in now {
            let isNew = lights[card.id] == nil
            let light = lights[card.id] ?? CALayer(), shadow = shadows[card.id] ?? CALayer()
            if isNew {
                lights[card.id] = light
                shadows[card.id] = shadow
                // Every light is under every card's shadow.
                layer.insertSublayer(light, above: fade)
                layer.addSublayer(shadow)
                style(light: light, shadow: shadow)
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            light.shadowPath = CGPath(roundedRect: card.frame.insetBy(dx: -2, dy: -2), cornerWidth: 13, cornerHeight: 13, transform: nil)
            shadow.shadowPath = CGPath(roundedRect: card.frame, cornerWidth: DeskView.cardRadius, cornerHeight: DeskView.cardRadius, transform: nil)
            CATransaction.commit()
            if isNew || before[card.id]?.inUse != card.inUse {
                light.fade("shadowOpacity", to: card.inUse ? colors?.glowOpacity ?? 0 : 0, animated: !isNew)
            }
        }
        for id in lights.keys where !cards.contains(where: { $0.id == id }) {
            lights.removeValue(forKey: id)?.removeFromSuperlayer()
            shadows.removeValue(forKey: id)?.removeFromSuperlayer()
        }
    }

    private func style(light: CALayer, shadow: CALayer) {
        guard let colors else { return }
        light.shadowColor = colors.glow.cgColor
        light.shadowOffset = .zero
        light.shadowRadius = 11
        light.shadowOpacity = 0
        // The same on every side: the gaps between cards stay even.
        shadow.shadowColor = colors.shadow.withAlphaComponent(1).cgColor
        shadow.shadowOpacity = Float(colors.shadow.alphaComponent)
        shadow.shadowRadius = colors.shadowRadius
        shadow.shadowOffset = .zero
    }

    private func restyle() {
        guard let colors else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.backgroundColor = colors.end.cgColor
        // Up to where it starts, the sidebar's color; then one smooth curve (no
        // corner in it where a straight fade would change pace).
        let stops = (0...24).map { CGFloat($0) / 24 }
        fade.colors = stops.map { colors.color(at: $0 * DeskColors.endAt).cgColor }
        fade.locations = stops.map { NSNumber(value: Double($0)) }
        side.backgroundColor = colors.side.cgColor
        for card in cards {
            guard let light = lights[card.id], let shadow = shadows[card.id] else { continue }
            style(light: light, shadow: shadow)
            light.shadowOpacity = card.inUse ? colors.glowOpacity : 0
        }
        CATransaction.commit()
        layout(in: place.bounds, from: place.start)
    }

    /// How strong the light behind a card is (0: none), for tests.
    func light(behind id: ObjectIdentifier) -> Float { lights[id]?.shadowOpacity ?? 0 }
}

/// A desk of its own, for panes that aren't in a window's split (`DeskSplitView`).
final class DeskView: NSView {
    /// Around the cards and between them.
    nonisolated static let gap: CGFloat = 12
    static let cardRadius: CGFloat = 11
    /// How far into the cards on each side a gap can be grabbed to resize.
    static let grabMargin: CGFloat = 4
    /// How long the light takes to come, go or move.
    static let fade: CFTimeInterval = 0.9

    let ground = DeskGround()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.addSublayer(ground.layer)
        setAccessibilityElement(false)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        ground.layout(in: bounds, from: 0)
    }
}

extension CALayer {
    /// Bring `key` to `value`, over the desk's fade; at once with Reduce Motion
    /// or in a scripted run.
    @MainActor func fade(_ key: String, to value: Any?, animated: Bool = true) {
        let from = (presentation() ?? self).value(forKeyPath: key)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        setValue(value, forKeyPath: key)
        CATransaction.commit()
        removeAnimation(forKey: "fade-" + key)
        guard animated, !AutomatedRun.isActive, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let move = CABasicAnimation(keyPath: key)
        move.fromValue = from
        move.toValue = value
        move.duration = DeskView.fade
        move.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        add(move, forKey: "fade-" + key)
    }
}

/// The window's split (sidebar, panes, Files), over the window's one desk: its
/// parts are clear, and its dividers draw nothing.
final class DeskSplitView: NSSplitView {
    let ground = DeskGround()
    /// After each layout pass: the cards moved with it.
    var onLayout: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.addSublayer(ground.layer)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var dividerColor: NSColor { .clear }
    override func drawDivider(in rect: NSRect) {}

    override func layout() {
        super.layout()
        ground.layout(in: bounds, from: arrangedSubviews.first.map { isSubviewCollapsed($0) ? 0 : max(0, $0.frame.maxX) } ?? 0)
        onLayout?()
    }
}

/// A folder window's content: its split. Without tabs it's the whole window,
/// its cards' title bars being the title bar. With macOS's tab bar, all of a
/// folder's (accounts, sidebar, desk) is one rounded page below the tabs, set in
/// a plain frame: the row with the tabs is the window's, the page the tab's.
final class DeskWindowContent: NSViewController {
    enum Tabs {
        case none
        /// In the traffic lights' row.
        case besideTrafficLights
        /// Full screen: in macOS's own row, at the screen's edge.
        case fullScreen
    }

    /// The frame around the page, and the page's corners.
    static let pageInset: CGFloat = 6
    static let pageRadius: CGFloat = 9
    /// Between the tabs' row and the page in full screen.
    nonisolated static let fullScreenGap: CGFloat = 4

    let split: DeskSplitController
    private(set) var tabs = Tabs.none
    /// In full screen, or on the way there (until it starts back).
    private(set) var isFullScreen = false
    var onFullScreenChange: (() -> Void)?
    /// While it's going there (true) or back.
    private var goingFullScreen: Bool?
    /// The tabs came or went, or moved to a row of their own.
    var onTabsChange: ((Tabs) -> Void)?
    /// How far down the page starts: below the tabs' row (0: no tabs).
    private(set) var pageTop: CGFloat = 0
    /// The frame's color.
    var rowColor: NSColor? { didSet { if rowColor != oldValue { view.layer?.backgroundColor = rowColor?.cgColor } } }
    private var edges: (top: NSLayoutConstraint, others: [NSLayoutConstraint])?
    private var layoutRect: NSKeyValueObservation?
    private var fullScreen: AnyCancellable?

    init(_ split: DeskSplitController) {
        self.split = split
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        view = NSView()
        view.wantsLayer = true
        addChild(split)
        let page = split.view
        page.wantsLayer = true
        page.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(page)
        let top = page.topAnchor.constraint(equalTo: view.topAnchor)
        let others = [page.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                      view.trailingAnchor.constraint(equalTo: page.trailingAnchor),
                      view.bottomAnchor.constraint(equalTo: page.bottomAnchor)]
        edges = (top, others)
        NSLayoutConstraint.activate([top] + others)
    }

    /// Be `window`'s content, and follow its tab bar as it comes and goes.
    func fill(_ window: NSWindow) {
        window.contentViewController = self
        layoutRect = window.observe(\.contentLayoutRect) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.followTabs() }
        }
        (window as? TrafficLightInsetWindow)?.onTabBarMove = { [weak self] in self?.followTabs() }
        fullScreen = Publishers.MergeMany([
            NSWindow.willEnterFullScreenNotification, NSWindow.didEnterFullScreenNotification,
            NSWindow.willExitFullScreenNotification, NSWindow.didExitFullScreenNotification,
        ].map { NotificationCenter.default.publisher(for: $0, object: window) }).sink { [weak self, weak window] note in
            MainActor.assumeIsolated {
                switch note.name {
                case NSWindow.willEnterFullScreenNotification: self?.goingFullScreen = true
                case NSWindow.willExitFullScreenNotification: self?.goingFullScreen = false
                default: self?.goingFullScreen = nil
                }
                switch note.name {
                case NSWindow.willEnterFullScreenNotification: (window as? TrafficLightInsetWindow)?.placeTabs(inFullScreen: true)
                case NSWindow.didExitFullScreenNotification: (window as? TrafficLightInsetWindow)?.placeTabs(inFullScreen: false)
                default: break
                }
                self?.followTabs()
            }
        }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        followTabs()
    }

    private func followTabs() {
        guard let window = view.window else { return }
        let isFullScreen = window.styleMask.contains(.fullScreen)
        if goingFullScreen == nil { (window as? TrafficLightInsetWindow)?.keepTabs(inFullScreen: isFullScreen) }
        (window as? TrafficLightInsetWindow)?.layoutTabs()
        let looksFullScreen = goingFullScreen ?? isFullScreen
        if looksFullScreen != self.isFullScreen {
            self.isFullScreen = looksFullScreen
            onFullScreenChange?()
        }
        let bars = window.titlebarAccessoryViewControllers.filter { $0.layoutAttribute == .bottom && !$0.isHidden }
        let tabs: Tabs = window.tabGroup?.isTabBarVisible != true ? .none : isFullScreen ? .fullScreen : .besideTrafficLights
        let top = Self.pageTop(tabs, covered: view.bounds.height - window.contentLayoutRect.maxY,
                               bar: bars.map(\.view.frame.height).reduce(0, +))
        guard top != pageTop || tabs != self.tabs else { return }
        pageTop = top
        edges?.top.constant = top
        guard tabs != self.tabs else { return }
        self.tabs = tabs
        // (In full screen the screen's edge is the frame.)
        edges?.others.forEach { $0.constant = tabs == .besideTrafficLights ? Self.pageInset : 0 }
        split.view.clipsToBounds = tabs != .none
        split.view.layer?.cornerRadius = tabs == .none ? 0 : Self.pageRadius
        onTabsChange?(tabs)
    }

    /// With tabs, below everything the title bar and they cover (however AppKit
    /// lays them out: nothing of a folder's is ever behind them), and the frame.
    /// In full screen the title bar comes and goes with the pointer: only the
    /// tabs' own `bar` counts.
    nonisolated static func pageTop(_ tabs: Tabs, covered: CGFloat, bar: CGFloat) -> CGFloat {
        switch tabs {
        case .none: 0
        case .besideTrafficLights: max(0, covered) + pageInset
        case .fullScreen: min(bar, covered) > 0 ? min(bar, covered) + fullScreenGap : 0
        }
    }

    /// A plain title bar's height on this macOS.
    static let titleBarHeight = NSWindow.frameRect(forContentRect: .zero, styleMask: [.titled]).height
}

/// The window's split, whose dividers are grabbed anywhere in the gap between
/// the cards: the divider itself is a point wide, at one edge of it.
final class DeskSplitController: NSSplitViewController {
    override func splitView(_ splitView: NSSplitView, effectiveRect proposed: NSRect, forDrawnRect drawn: NSRect,
                            ofDividerAt index: Int) -> NSRect {
        let usual = super.splitView(splitView, effectiveRect: proposed, forDrawnRect: drawn, ofDividerAt: index)
        // The sidebar's gap is after its divider, Files' before it.
        let isSidebars = index == 0
        let item = isSidebars ? 0 : index + 1
        guard splitViewItems.indices.contains(item), !splitViewItems[item].isCollapsed else { return usual }
        let gap = NSRect(x: isSidebars ? drawn.minX : drawn.maxX - DeskView.gap, y: drawn.minY,
                         width: DeskView.gap, height: drawn.height)
        return gap.insetBy(dx: -DeskView.grabMargin, dy: 0)
    }
}

// MARK: - Full screen

/// Black rounded corners on a window in full screen, so its square ones don't
/// meet the display's edge (Settings ▸ Appearance; on unless turned off). They
/// curve around the desk's cards. Layers over the window's content, not views:
/// clicks go through, and a split view would take a view for one of its panes.
@MainActor
final class ScreenCorners {
    static let defaultsKey = "RoundCornersInFullScreen"
    /// Posted (object nil) when the setting changes.
    static let didChange = Notification.Name("RoundCornersInFullScreenDidChange")
    static let radius = DeskView.cardRadius + DeskView.gap

    static var isOn: Bool {
        get { UserDefaults.standard.object(forKey: defaultsKey) as? Bool ?? true }
        set {
            guard newValue != isOn else { return }
            UserDefaults.standard.set(newValue, forKey: defaultsKey)
            NotificationCenter.default.post(name: didChange, object: nil)
        }
    }

    private weak var window: NSWindow?
    private let isOn: () -> Bool
    private var isFullScreen: Bool
    private var observers: Set<AnyCancellable> = []
    private(set) var layers: [CAShapeLayer] = []

    init(_ window: NSWindow, isOn: @escaping () -> Bool = { ScreenCorners.isOn }) {
        self.window = window
        self.isOn = isOn
        isFullScreen = window.styleMask.contains(.fullScreen)
        // Gone before the window shrinks back: it has corners of its own.
        for (name, full) in [(NSWindow.didEnterFullScreenNotification, true), (NSWindow.willExitFullScreenNotification, false)] {
            NotificationCenter.default.publisher(for: name, object: window).sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isFullScreen = full
                    self?.update()
                }
            }.store(in: &observers)
        }
        NotificationCenter.default.publisher(for: NSWindow.didResizeNotification, object: window)
            .merge(with: NotificationCenter.default.publisher(for: Self.didChange))
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.update() } }
            .store(in: &observers)
        update()
    }

    private func update() {
        guard isFullScreen, isOn(), let content = window?.contentView else {
            layers.forEach { $0.removeFromSuperlayer() }
            layers = []
            return
        }
        content.wantsLayer = true
        guard let host = content.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if layers.isEmpty {
            // The same four whichever way up the content is.
            layers = [(0, 0), (1, 0), (0, 1), (1, 1)].map { Self.corner(right: $0 == 1, far: $1 == 1) }
        }
        for layer in layers where layer.superlayer !== host { host.addSublayer(layer) }
        let bounds = host.bounds, r = Self.radius
        for (layer, at) in zip(layers, [(bounds.minX, bounds.minY), (bounds.maxX - r, bounds.minY),
                                        (bounds.minX, bounds.maxY - r), (bounds.maxX - r, bounds.maxY - r)]) {
            layer.frame = CGRect(x: at.0, y: at.1, width: r, height: r)
        }
    }

    /// A square of black, less the quarter circle on its inner side.
    private static func corner(right: Bool, far: Bool) -> CAShapeLayer {
        let r = radius, path = CGMutablePath()
        path.addRect(CGRect(x: 0, y: 0, width: r, height: r))
        path.addEllipse(in: CGRect(x: right ? -r : 0, y: far ? -r : 0, width: 2 * r, height: 2 * r))
        let layer = CAShapeLayer()
        layer.path = path
        layer.fillRule = .evenOdd
        layer.fillColor = .black
        layer.masksToBounds = true   // the rest of the circle
        layer.zPosition = 1000       // over the views' own layers
        return layer
    }
}

// MARK: - The account rail

/// The accounts down the sidebar's leading edge: a tile each (its letter,
/// and where it runs), the one whose chats are listed ringed; Add Account at
/// the foot. An account in two places is two tiles.
struct AccountRail: View {
    struct Tile: Identifiable, Equatable {
        let place: AgentPlace
        let title: String
        /// "Sandbox · Running".
        let placeLine: String
        var needsYou = false
        var isWorking = false
        /// Its sandbox is being made, rebuilt, started or stopped.
        var isBuilding = false
        var id: AgentPlace { place }

        /// The first letter or digit of its name ("?" when there's none).
        var letter: String { title.first { $0.isLetter || $0.isNumber }.map { String($0).uppercased() } ?? "?" }
    }

    /// As wide as the traffic lights over it, centered.
    nonisolated static let width: CGFloat = 78

    var tiles: [Tile] = []
    var shown: AgentPlace?
    var colors: DeskColors
    /// Room for the traffic lights over it (less where they're in the tabs' row).
    var topInset: CGFloat = 46
    var onPick: (AgentPlace) -> Void = { _ in }
    var onAdd: () -> Void = {}
    var menu: (AgentPlace) -> NSMenu? = { _ in nil }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(showsIndicators: false) {
                VStack(spacing: 12) {
                    ForEach(tiles) { tile in
                        AccountTile(tile: tile, isShown: tile.place == shown, colors: colors) { onPick(tile.place) }
                            .overlay { MenuCatcher { menu(tile.place) } }
                    }
                }
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity)
            }
            Button(action: onAdd) {
                Image(systemName: "person.badge.plus")
                    .font(.role(.title))
                    .foregroundStyle(Color(nsColor: colors.dim))
                    .frame(width: 38, height: 38)
                    .overlay {
                        RoundedRectangle(cornerRadius: 11)
                            .strokeBorder(Color(nsColor: colors.faint), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                    }
                    .contentShape(.rect(cornerRadius: 11))
            }
            .buttonStyle(.plain)
            .help("Add Account…")
            .accessibilityLabel("Add Account")
            .accessibilityIdentifier("sidebar-add-account")
            .padding(.vertical, 14)
        }
        .padding(.top, topInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: colors.rail))
        .ignoresSafeArea()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Accounts")
    }
}

private struct AccountTile: View {
    let tile: AccountRail.Tile
    let isShown: Bool
    let colors: DeskColors
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(tile.letter)
                .font(.mark(15, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 38, height: 38)
                .background(Color(nsColor: colors.avatar), in: .rect(cornerRadius: 11))
                .brightness(isHovered && !isShown ? 0.06 : 0)
                .padding(4)
                .overlay {
                    if isShown { RoundedRectangle(cornerRadius: 14).strokeBorder(Color(nsColor: colors.ink), lineWidth: 2) }
                }
                // Over the ring, each on a patch of the rail.
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: tile.place.runner.symbolName)
                        .font(.mark(10, weight: .semibold))
                        .foregroundStyle(tile.place.isMac ? .orange : .blue)
                        .frame(width: 20, height: 18)
                        .background(Color(nsColor: colors.rail), in: .rect(cornerRadius: 7))
                        .offset(x: 4, y: 3)
                }
                .overlay(alignment: .topLeading) {
                    if tile.isBuilding {
                        ProgressView()
                            .controlSize(.mini)
                            .frame(width: 14, height: 14)
                            .background(Color(nsColor: colors.rail), in: .circle)
                            .offset(x: -2, y: -2)
                    } else if tile.needsYou || tile.isWorking {
                        Circle().fill(Color(nsColor: tile.needsYou ? SidebarPalette.needsYou : .sessionWorking))
                            .frame(width: 10, height: 10)
                            .padding(2)
                            .background(Color(nsColor: colors.rail), in: .circle)
                            .offset(x: -1, y: -1)
                    }
                }
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("\(tile.title)\n\(tile.placeLine)")
        .accessibilityLabel("\(tile.title), \(tile.placeLine)"
                            + (tile.isBuilding ? ", building" : tile.needsYou ? ", needs you" : tile.isWorking ? ", working" : ""))
        .accessibilityAddTraits(isShown ? .isSelected : [])
        .accessibilityIdentifier(tile.place.isMac ? "sidebar-account-mac" : "sidebar-account-sandbox")
    }
}

/// A right-click's AppKit menu over a SwiftUI view; every other event goes through.
private struct MenuCatcher: NSViewRepresentable {
    let menu: () -> NSMenu?

    func makeNSView(context: Context) -> Catcher { Catcher() }
    func updateNSView(_ view: Catcher, context: Context) { view.make = menu }

    final class Catcher: NSView {
        var make: () -> NSMenu? = { nil }
        override func menu(for event: NSEvent) -> NSMenu? { make() }
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent,
                  event.type == .rightMouseDown || event.type == .leftMouseDown && event.modifierFlags.contains(.control) else { return nil }
            return super.hitTest(point)
        }
    }
}
