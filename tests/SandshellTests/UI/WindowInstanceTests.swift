import AppKit
import Foundation
import Testing
@testable import Sandshell

// Tests for what keeps several windows on one folder apart: the instance index
// a new window takes (`MainWindowController.freeInstanceIndex`, and
// `instanceIndex(requested:used:)` for one restored at launch, which picks its
// frame, split and Files autosave names) and the key its pane layout is saved
// under (`PaneTreeController.layoutKey`). Paths are under `/srv`, which doesn't
// exist, so nothing on disk is consulted.

struct WindowInstanceIndexTests {
    @Test("A new window takes the lowest index no open window on its folder holds", arguments: [
        ([], 0),
        ([0], 1),
        ([0, 1], 2),
        ([1], 0),
        ([0, 2], 1),
        ([1, 2], 0),
        ([2, 0, 1], 3),
    ] as [([Int], Int)])
    func freeIndex(used: [Int], expected: Int) {
        #expect(MainWindowController.freeInstanceIndex(used: used) == expected)
    }

    @Test("A restored window keeps the index it had unless an open window holds it", arguments: [
        (nil, [], 0),
        (nil, [0, 2], 1),
        (2, [0], 2),
        (0, [], 0),
        (1, [0, 1], 2),
        (-1, [], 0),
    ] as [(Int?, [Int], Int)])
    func requestedIndex(requested: Int?, used: [Int], expected: Int) {
        #expect(MainWindowController.instanceIndex(requested: requested, used: used) == expected)
    }

    @Test func duplicatingAfterTheFirstWindowClosedKeepsOpenWindowsApart() {
        var open: [Int] = []
        open.append(MainWindowController.freeInstanceIndex(used: open))   // the folder's window
        open.append(MainWindowController.freeInstanceIndex(used: open))   // Duplicate Window
        open.removeFirst()                                                // close the first
        open.append(MainWindowController.freeInstanceIndex(used: open))   // Duplicate again
        #expect(Set(open).count == open.count, "open windows' indexes \(open) collide")
    }
}

struct WindowTitleTests {
    @Test("A window is named for the app and its folder alone, its tab for the folder", arguments: [
        (0, "Sandshell - gathr", "gathr"), (1, "Sandshell - gathr 2", "gathr 2"),
    ])
    func titles(instance: Int, window: String, tab: String) {
        let root = URL(filePath: "/Users/me/Code/gathr", directoryHint: .isDirectory)
        #expect(MainWindowController.windowTitle(root, instanceIndex: instance) == window)
        #expect(MainWindowController.tabTitle(root, instanceIndex: instance) == tab)
    }
}

struct PaneLayoutKeyTests {
    private let root = URL(fileURLWithPath: "/srv/project")

    @Test func theFirstWindowKeepsTheFolderKey() {
        #expect(PaneTreeController.layoutKey(root: root, instanceIndex: 0) == "paneLayout:/srv/project")
    }

    @Test func eachWindowOnAFolderSavesUnderItsOwnKey() {
        let keys = (0..<4).map { PaneTreeController.layoutKey(root: root, instanceIndex: $0) }
        #expect(Set(keys).count == keys.count)
        #expect(keys[2] == "paneLayout:/srv/project#2")
    }

    @Test func theKeyNamesTheStandardizedFolder() {
        let unstandardized = URL(fileURLWithPath: "/srv/other/../project")
        #expect(PaneTreeController.layoutKey(root: unstandardized, instanceIndex: 1) == "paneLayout:/srv/project#1")
    }
}

/// Black rounded corners, only in full screen (`ScreenCorners`). The window
/// isn't really taken there: it's told it was, as AppKit does.
@MainActor
struct ScreenCornersTests {
    private let window: NSWindow = {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }()

    private func post(_ name: Notification.Name) { NotificationCenter.default.post(name: name, object: window) }

    /// Whether a point of the content is under black.
    private func isBlack(_ corners: ScreenCorners, _ x: CGFloat, _ y: CGFloat) -> Bool {
        corners.layers.contains { layer in
            layer.frame.contains(CGPoint(x: x, y: y))
                && layer.path?.contains(CGPoint(x: x - layer.frame.minX, y: y - layer.frame.minY), using: .evenOdd) == true
        }
    }

    @Test func theyComeAndGoWithFullScreenAndFollowItsSize() throws {
        let corners = ScreenCorners(window, isOn: { true })
        #expect(corners.layers.isEmpty, "a window has its own corners")
        post(NSWindow.didEnterFullScreenNotification)
        for size in [NSSize(width: 400, height: 300), NSSize(width: 640, height: 500)] {
            window.setContentSize(size)
            post(NSWindow.didResizeNotification)
            let (w, h) = (try #require(window.contentView).bounds.width, try #require(window.contentView).bounds.height)
            for (x, y) in [(1, 1), (w - 1, 1), (1, h - 1), (w - 1, h - 1)] { #expect(isBlack(corners, x, y), "\(x), \(y)") }
            let r = ScreenCorners.radius + 1   // past the corner's own edge
            for (x, y) in [(r, r), (w - r, r), (r, h - r), (w - r, h - r), (r / 2, r / 2), (w / 2, 1), (w / 2, h / 2)] {
                #expect(!isBlack(corners, x, y), "\(x), \(y)")
            }
        }
        #expect(window.contentView?.layer?.sublayers?.filter { $0 is CAShapeLayer }.count == 4)
        post(NSWindow.willExitFullScreenNotification)
        #expect(corners.layers.isEmpty && window.contentView?.layer?.sublayers?.contains { $0 is CAShapeLayer } != true)
    }

    @Test func turnedOffOrOnWhileInFullScreen() {
        var isOn = false
        let corners = ScreenCorners(window, isOn: { isOn })
        post(NSWindow.didEnterFullScreenNotification)
        #expect(corners.layers.isEmpty)
        isOn = true
        NotificationCenter.default.post(name: ScreenCorners.didChange, object: nil)
        #expect(corners.layers.count == 4)
        isOn = false
        NotificationCenter.default.post(name: ScreenCorners.didChange, object: nil)
        #expect(corners.layers.isEmpty)
    }
}

/// A folder window's content below macOS's tab bar (`DeskWindowContent`), and
/// what's saved of windows that are tabs together (`OpenWindows.inTabOrder`),
/// with real tabbed windows nobody sees.
@MainActor
struct WindowTabTests {
    private func window(_ title: String) -> (window: TrafficLightInsetWindow, content: DeskWindowContent) {
        let window = TrafficLightInsetWindow(
            contentRect: NSRect(x: 100, y: 100, width: 900, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.title = title
        window.tabbingIdentifier = "SandshellTests"
        let split = DeskSplitController()
        let splitView = DeskSplitView()
        // As the app's window sets it up: AppKit traps loading it with the usual divider.
        splitView.isVertical = true
        splitView.dividerStyle = .thin
        split.splitView = splitView
        let desk = NSViewController()
        desk.view = NSView()   // before it's added: there's no nib to load
        split.addSplitViewItem(NSSplitViewItem(viewController: desk))
        let content = DeskWindowContent(split)
        content.fill(window)
        window.setContentSize(NSSize(width: 900, height: 600))
        return (window, content)
    }

    /// Wait (2 s at most) for AppKit to bring the tab bar in or take it away.
    private func settles(_ done: () -> Bool) async throws -> Bool {
        for _ in 0..<40 {
            if done() { return true }
            try await Task.sleep(for: .milliseconds(50))
        }
        return done()
    }

    @Test("With tabs, the page starts below all that's covered", arguments: [
        (.none, 32, 0, 0),                    // no tabs: to the top, as ever
        (.besideTrafficLights, 32, 0, 38),    // tabs in the traffic lights' row, and the frame
        (.besideTrafficLights, 68, 36, 74),   // in a row of their own under it
        (.fullScreen, 36, 36, 36),            // full screen, tabs at the top
        (.fullScreen, 68, 36, 36),            // and the title bar out over them
        (.fullScreen, 0, 36, 0),              // the tabs put away
    ] as [(DeskWindowContent.Tabs, CGFloat, CGFloat, CGFloat)])
    func top(tabs: DeskWindowContent.Tabs, covered: CGFloat, bar: CGFloat, expected: CGFloat) {
        #expect(DeskWindowContent.pageTop(tabs, covered: covered, bar: bar) == expected)
    }

    /// The tabs' own view, wherever AppKit has it in the title bar.
    private func tabs(in view: NSView?) -> NSView? {
        guard let view else { return nil }
        if NSStringFromClass(type(of: view)) == "NSTabBar" { return view }
        return view.subviews.lazy.compactMap { tabs(in: $0) }.first
    }

    @Test func tabsAreInTheTrafficLightsRowBetweenTheButtonsWithOnePageBelow() async throws {
        let (a, content) = window("Alpha"), (b, _) = window("Beta")
        defer { a.close(); b.close() }
        var clicks: [String] = []
        a.onToggleSidebar = { clicks.append("sidebar") }
        a.onToggleSettings = { clicks.append("settings") }
        a.trafficLightCenterFromTop = TrafficLightInsetWindow.lightsCenter
        content.onTabsChange = { [weak a] tabs in
            let hasRow = tabs == .besideTrafficLights
            a?.trafficLightCenterFromTop = hasRow ? TrafficLightInsetWindow.tabRowCenter : TrafficLightInsetWindow.lightsCenter
            a?.hasTabRow = hasRow
        }
        a.orderBack(nil)
        a.layoutIfNeeded()
        let page = content.split.view
        #expect(page.frame == content.view.bounds, "alone, it fills the window")
        #expect(a.titlebarAccessoryViewControllers.isEmpty)

        a.addTabbedWindow(b, ordered: .above)
        a.tabGroup?.selectedWindow = a
        try #require(await settles { content.tabs == .besideTrafficLights })
        for width in [900.0, 1300, 700] {
            a.setContentSize(NSSize(width: width, height: 600))
            a.layoutIfNeeded()
            func place(_ view: NSView) -> NSRect { view.convert(view.bounds, to: nil) }
            let bar = place(try #require(tabs(in: a.contentView?.superview))), zoom = place(try #require(a.standardWindowButton(.zoomButton)))
            let sidebar = place(a.sidebarButton.button), settings = place(a.settingsButton.button), below = place(page)
            for (name, it) in [("lights", zoom), ("sidebar", sidebar), ("settings", settings)] {
                #expect(abs(bar.midY - it.midY) <= 1, "\(name) at \(it), tabs at \(bar)")
            }
            #expect(zoom.maxX < sidebar.minX && sidebar.maxX <= bar.minX, "\(zoom), \(sidebar), \(bar)")
            #expect(bar.maxX <= settings.minX && settings.maxX <= width && settings.maxX > width - 16, "\(bar), \(settings) in \(width)")
            #expect(bar.minY >= below.maxY && sidebar.minY >= below.maxY && bar.maxY <= a.frame.height, "tabs at \(bar), page to \(below.maxY)")
            #expect(below == NSRect(x: 6, y: 6, width: width - 12, height: 600 - 6 - 38))
        }
        #expect(page.layer?.cornerRadius == DeskWindowContent.pageRadius && page.clipsToBounds)

        // Where they show is where they're clicked.
        let frameView = try #require(a.contentView?.superview)
        for button in [a.sidebarButton.button, a.settingsButton.button] {
            let middle = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: frameView.superview)
            let hit = try #require(frameView.hitTest(middle))
            #expect(hit === button || hit.isDescendant(of: button), "\(hit)")
            #expect(button.accessibilityPerformPress())
        }
        #expect(clicks == ["sidebar", "settings"])

        // As going into full screen does, and back: macOS's own row, still nothing behind it.
        a.placeTabs(inFullScreen: true)
        #expect(try await settles { a.contentLayoutRect.maxY < 600 - DeskWindowContent.titleBarHeight - 1 })
        a.layoutIfNeeded()
        #expect(page.convert(page.bounds, to: nil).maxY <= a.contentLayoutRect.maxY)
        a.placeTabs(inFullScreen: false)
        #expect(try await settles { content.pageTop == 38 }, "\(content.pageTop)")

        b.moveTabToNewWindow(nil)
        #expect(try await settles { content.tabs == .none })
        a.layoutIfNeeded()
        #expect(page.frame == content.view.bounds && page.layer?.cornerRadius == 0, "and back")
        #expect(!a.titlebarAccessoryViewControllers.contains { $0 is TabRowButton })
    }

    @Test func tabsAreSavedInTheirOrderWithTheOneInFront() async throws {
        let made = ["a", "b", "c", "d"].map { window($0).window }
        defer { made.forEach { $0.close() } }
        // Opened a, b, c, d; b and d are tabs with d first.
        made[0].orderBack(nil)
        made[3].orderBack(nil)
        made[3].addTabbedWindow(made[1], ordered: .above)
        made[3].tabGroup?.selectedWindow = made[1]
        #expect(made[3].isBehindAnotherTab && !made[1].isBehindAnotherTab && !made[0].isBehindAnotherTab)
        #expect(!made[0].isOneOfSeveralTabs && made[3].isOneOfSeveralTabs)

        let saved = OpenWindows.inTabOrder(made.enumerated().map { index, window in
            (.init(root: URL(filePath: "/srv/\(window.title)"), instanceIndex: index), window)
        })
        #expect(saved.map(\.root.lastPathComponent) == ["a", "d", "b", "c"])
        #expect(saved.map(\.instanceIndex) == [0, 3, 1, 2])
        #expect(saved.map(\.tabGroup) == [nil, 0, 0, nil])
        #expect(saved.map(\.isSelectedTab) == [false, false, true, false])
    }

    /// An agent's browser goes on while its tab is behind another, and is back in its pane with it.
    @Test func aBrowserWorksBehindAnotherTabAndComesBack() async throws {
        let a = window("A").window, b = window("B").window
        let page = BrowserPage(reach: .mac, dataStore: .nonPersistent())
        defer { page.close(); a.close(); b.close() }
        let pane = WebContainer.Holder(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        a.contentView?.addSubview(pane)
        pane.hold(page)
        a.orderBack(nil)
        #expect(try await page.eval("1 + 1") == "2")
        #expect(page.web.superview === pane, "in front, it's used where it is")

        a.addTabbedWindow(b, ordered: .above)
        a.tabGroup?.selectedWindow = b
        try #require(a.isBehindAnotherTab)
        #expect(try await page.eval("2 + 2") == "4")
        #expect(page.isOffscreen && page.offscreenWindow.isVisible)
        #expect(page.offscreenWindow.collectionBehavior.contains(.transient), "Mission Control leaves it out")

        a.tabGroup?.selectedWindow = a
        // (AppKit says so when its tab comes to the front; these windows never become key.)
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: a)
        #expect(page.web.superview === pane && page.web.frame == pane.bounds)
        #expect(!page.offscreenWindow.isVisible, "no empty window is left")
    }

    /// Once each, with tabbed windows up: were macOS to add its own, they'd be there twice.
    @Test func theWindowMenuHasTheTabCommandsOnce() async throws {
        let before = (NSApp.mainMenu, NSApp.windowsMenu, NSApp.helpMenu)
        defer { (NSApp.mainMenu, NSApp.windowsMenu, NSApp.helpMenu) = before }
        MainMenu.install(appName: "Sandshell")
        let a = window("A").window, b = window("B").window
        defer { a.close(); b.close() }
        a.orderBack(nil)
        a.addTabbedWindow(b, ordered: .above)
        try #require(await settles { a.tabGroup?.isTabBarVisible == true })
        let actions = try #require(NSApp.mainMenu).items.compactMap(\.submenu).flatMap(\.items).compactMap(\.action)
        for action in [#selector(NSWindow.selectNextTab(_:)), #selector(NSWindow.selectPreviousTab(_:)),
                       #selector(NSWindow.moveTabToNewWindow(_:)), #selector(NSWindow.mergeAllWindows(_:)), #selector(NSWindow.toggleTabBar(_:))] {
            #expect(actions.filter { $0 == action }.count == 1, "\(action)")
        }
    }
}
