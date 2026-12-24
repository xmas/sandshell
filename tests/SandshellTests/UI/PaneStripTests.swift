import AppKit
import Testing
@testable import Sandshell

/// The pane strip's condensing rule (`PaneStripCondensing`), by the strip's
/// own width: the name always; the branch chip beside it from 360 pt, and the
/// view switch from 560 (under that they're in ⋯ only).
struct PaneStripCondensingTests {
    typealias Rule = PaneStripCondensing

    @Test("Each width spells out what the rule says", arguments: [
        (1100, true, true), (560, true, true), (559, true, false), (360, true, false), (359, false, false), (200, false, false),
    ] as [(CGFloat, Bool, Bool)])
    func condensing(width: CGFloat, branch: Bool, switches: Bool) {
        #expect(Rule(width: width) == Rule(branch: branch, switches: switches))
    }

    @Test(.tags(.edgeCase), arguments: [0, -20] as [CGFloat])
    func noWidthHasNoChip(width: CGFloat) {
        #expect(Rule(width: width) == Rule(branch: false, switches: false))
    }

    @Test("Narrowing only ever takes away", arguments: [700, 360, 300] as [CGFloat])
    func narrowerNeverShowsMore(width: CGFloat) {
        #expect(!Rule(width: width - 1).branch || Rule(width: width).branch)
    }
}

/// When the crumbs the rule shows still don't fit, the least specific gives
/// way first, each down to its minimum (`PaneStripView.crumbWidths`).
@MainActor
struct CrumbWidthsTests {
    // sandbox, folder, branch, name — lowest priority first.
    private let natural: [CGFloat] = [120, 100, 90, 150]
    private let minimum: [CGFloat] = [26, 26, 48, 72]

    @Test func roomEnoughKeepsEveryNaturalWidth() {
        #expect(PaneStripView.crumbWidths(natural: natural, minimum: minimum, room: 460) == natural)
        #expect(PaneStripView.crumbWidths(natural: natural, minimum: minimum, room: 1000) == natural)
    }

    @Test("The sandbox gives way first, then the folder, the branch, the name", arguments: [
        (400, [60, 100, 90, 150]),
        (300, [26, 34, 90, 150]),
        (250, [26, 26, 48, 150]),
        (200, [26, 26, 48, 100]),
        (172, [26, 26, 48, 72]),
    ] as [(CGFloat, [CGFloat])])
    func givesWayInOrder(room: CGFloat, expected: [CGFloat]) {
        #expect(PaneStripView.crumbWidths(natural: natural, minimum: minimum, room: room) == expected)
    }

    @Test(.tags(.edgeCase)) func neverBelowTheMinimumsEvenWithNoRoom() {
        #expect(PaneStripView.crumbWidths(natural: natural, minimum: minimum, room: 0) == minimum)
    }
}

/// The view switch shows the view a session is in now, and only for agents
/// that can chat (ACP) running in their own sandbox.
struct PaneViewModeTests {
    private func session(_ agent: AgentKind, chat: Bool, in containerAgent: AgentKind? = nil) -> Session {
        Session(folderID: UUID(), agent: agent, name: "s", order: 0, workdir: "/workspace",
                createdAt: Date(timeIntervalSince1970: 1_700_000_000), containerAgent: containerAgent, isChat: chat)
    }

    @Test("A chat shows Chat, a terminal Terminal", arguments: [AgentKind.claude, .codex, .gemini])
    func current(agent: AgentKind) {
        #expect(PaneViewMode.current(for: session(agent, chat: true)) == .chat)
        #expect(PaneViewMode.current(for: session(agent, chat: false)) == .terminal)
    }

    @Test func anAgentThatCantChatHasNoSwitch() {
        #expect(PaneViewMode.current(for: session(.shell, chat: false)) == nil)
    }

    @Test func aTerminalOnlySessionHasNoSwitch() {
        #expect(PaneViewMode.current(for: session(.claude, chat: false, in: .codex)) == nil)
    }
}

/// What VoiceOver hears for the branch crumb: the branch, then the lines
/// changed, with "line" agreeing with the count.
@MainActor
struct BranchCrumbLabelTests {
    @Test(arguments: [
        (1, 0, "main, 1 line added, 0 removed"),
        (5, 2, "main, 5 lines added, 2 removed"),
        (0, 3, "main, 0 lines added, 3 removed"),
    ] as [(Int, Int, String)])
    func lineCounts(added: Int, removed: Int, expected: String) {
        #expect(PaneStripView.branchAccessibilityLabel("main", added: added, removed: removed) == expected)
    }

    @Test func noChangesReadsJustTheBranch() {
        #expect(PaneStripView.branchAccessibilityLabel("main", added: 0, removed: 0) == "main")
    }
}

/// Pane layouts an earlier build saved, with Files leaves (Files was a pane
/// then): restored without them, splits left with one child collapsed, the
/// survivors keeping their shares.
struct SavedPaneLayoutTests {
    private let a = UUID(uuidString: "AAAAAAAA-0000-4000-8000-000000000001")!
    private let b = UUID(uuidString: "BBBBBBBB-0000-4000-8000-000000000002")!

    private func decode(_ json: String) throws -> SavedPaneLayout {
        try JSONDecoder().decode(SavedPaneLayout.self, from: Data(json.utf8))
    }

    @Test func aSessionBesideFilesBecomesTheSessionAlone() throws {
        let saved = try decode(#"""
            {"axis":"horizontal","fractions":[0.6,0.4],"children":[
              {"session":"\#(a.uuidString)"},
              {"files":{"session":"\#(a.uuidString)","folder":"/srv/project"}}]}
            """#)
        #expect(saved.withoutFiles() == SavedPaneLayout(session: a))
    }

    @Test func survivorsKeepTheirShares() throws {
        let saved = try decode(#"""
            {"axis":"horizontal","fractions":[0.3,0.3,0.4],"children":[
              {"session":"\#(a.uuidString)"},
              {"files":{"folder":"/srv/project"}},
              {"axis":"vertical","fractions":[0.5,0.5],"children":[{"files":{"folder":"/srv"}},{"session":"\#(b.uuidString)"}]}]}
            """#)
        let cleaned = try #require(saved.withoutFiles())
        #expect(cleaned.axis == .horizontal)
        #expect(cleaned.children == [SavedPaneLayout(session: a), SavedPaneLayout(session: b)])
        let shares = try #require(cleaned.fractions)
        #expect(shares.count == 2)
        #expect(abs(shares[0] - 0.3 / 0.7) < 0.0001)
        #expect(abs(shares[1] - 0.4 / 0.7) < 0.0001)
    }

    @Test func aLayoutOfOnlyFilesLeavesNothing() throws {
        let saved = try decode(#"""
            {"axis":"vertical","children":[{"files":{"folder":"/srv/a"}},{"files":{"folder":"/srv/b"}}]}
            """#)
        #expect(saved.withoutFiles() == nil)
        #expect(try decode(#"{"files":{"folder":"/srv/a"}}"#).withoutFiles() == nil)
    }

    @Test("A layout without Files comes back as it was", arguments: [
        #"{"session":"AAAAAAAA-0000-4000-8000-000000000001"}"#,
        #"{}"#,
        #"{"axis":"vertical","fractions":[0.25,0.75],"children":[{"session":"AAAAAAAA-0000-4000-8000-000000000001"},{}]}"#,
    ])
    func noFilesNoChange(json: String) throws {
        let saved = try decode(json)
        #expect(saved.withoutFiles() == saved)
    }

    @Test(.tags(.edgeCase)) func sharesThatDontMatchTheChildrenAreDropped() throws {
        let saved = try decode(#"""
            {"axis":"horizontal","fractions":[1],"children":[{},{},{"files":{"folder":"/srv"}}]}
            """#)
        let cleaned = try #require(saved.withoutFiles())
        #expect(cleaned.children?.count == 2)
        #expect(cleaned.fractions == nil, "equal shares, as for a fresh split")
    }

    @Test func whatsSavedNowHasNoFilesKey() throws {
        let layout = SavedPaneLayout(axis: .horizontal, children: [SavedPaneLayout(session: a), SavedPaneLayout()],
                                     fractions: [0.5, 0.5])
        let json = String(decoding: try JSONEncoder().encode(layout), as: UTF8.self)
        #expect(!json.contains("files"))
        #expect(try decode(json) == layout)
    }
}

/// Where a chat's next app goes: beside the chat, then under the first one,
/// then in that row.
struct AppSpotTests {
    @Test func theFirstIsBesideTheChatTheRestUnderIt() {
        #expect((0..<4).map { PaneTreeController.spot(forApp: $0) } == [.besideChat, .under, .inRow, .inRow])
    }
}

/// The ways to arrange a chat (0) and its apps (1…).
struct DeskLayoutTests {
    @Test(arguments: DeskLayout.allCases, [true, false])
    func everyLayoutFillsTheDeskOnce(layout: DeskLayout, trailing: Bool) throws {
        for apps in 1...5 where DeskLayout.available(apps: apps).contains(layout) {
            let frames = try #require(DeskArrangement(layout: layout, chatTrailing: trailing).shape(apps: apps)).frames
            #expect(frames.count == apps + 1)
            #expect(abs(frames.reduce(0) { $0 + $1.width * $1.height } - 1) < 0.001, "\(layout) with \(apps): \(frames)")
            for (i, a) in frames.enumerated() {
                for b in frames[(i + 1)...] {
                    let both = a.intersection(b)
                    #expect(both.isNull || both.width * both.height < 0.001, "\(layout) with \(apps): \(a) is over \(b)")
                }
            }
            if DeskArrangement(layout: layout).hasSides { #expect((frames[0].midX > 0.5) == trailing) }
        }
    }

    @Test func aGridNeedsThreeApps() {
        #expect(!DeskLayout.available(apps: 2).contains(.grid) && DeskLayout.available(apps: 3).contains(.grid))
        #expect(DeskArrangement(layout: .grid).shape(apps: 2) == DeskArrangement(layout: .stack).shape(apps: 2))
        #expect(DeskLayout.available(apps: 0).isEmpty && DeskArrangement(layout: .stack).shape(apps: 0) == nil)
    }

    @Test func itIsSavedWithThePanes() throws {
        var layout = SavedPaneLayout(session: UUID())
        layout.arrangement = DeskArrangement(layout: .focus, chatTrailing: true)
        #expect(try JSONDecoder().decode(SavedPaneLayout.self, from: JSONEncoder().encode(layout)) == layout)
    }
}

/// The chat's mark on its strip: its badge in the sidebar.
@MainActor
struct SessionMarkTests {
    @Test func looksAsTheSidebarHasIt() {
        let badge = AgentBadgeView(side: 20, fontSize: 9, radius: 6)
        badge.configure(.claude)
        #expect(badge.debugText == nil && badge.debugColor == AgentKind.claude.badgeColor.cgColor, "its agent's logo and color")
        badge.configure(.claude, tint: DesignColor.teal.color, icon: .text("7"))
        #expect(badge.debugText == "7" && badge.debugColor == DesignColor.teal.color.cgColor)
        badge.configure(.claude, tint: DesignColor.pink.color, icon: .symbol("hammer"))
        #expect(badge.debugText == nil && badge.debugColor == DesignColor.pink.color.cgColor)
        badge.configure(.shell, icon: .symbol("no.such.symbol"))
        #expect(badge.debugText == AgentKind.shell.badgeGlyph, "one this macOS doesn't have: its agent's")
    }
}

/// An app's bar: what it is, and who's using it, in the window's colors.
@MainActor
struct AppStripTests {
    private func find<T: NSView>(_ id: String, in view: NSView) -> T? {
        if view.accessibilityIdentifier() == id, let v = view as? T { return v }
        for sub in view.subviews { if let found: T = find(id, in: sub) { return found } }
        return nil
    }

    private let desk = DeskColors(sidebarHex: "2B3550", dark: true)

    private func strip(_ shown: PaneStripView.Shown, user: String?) -> PaneStripView {
        let strip = PaneStripView(frame: NSRect(x: 0, y: 0, width: 700, height: PaneStripView.height))
        strip.applyTheme(.base(dark: true))
        strip.desk = desk
        strip.setName("Pancakes")
        strip.shown = shown
        strip.user = user
        strip.layoutSubtreeIfNeeded()
        return strip
    }

    @Test func itSaysWhoIsUsingItOnlyWhileTheyAre() throws {
        let s = strip(.app(kind: "Browser", symbol: "globe", tint: nil), user: "Claude")
        let label: NSTextField = try #require(find("pane-app-user", in: s))
        #expect(!label.isHidden && label.stringValue == "Claude is using it")
        #expect(s.layer?.backgroundColor == desk.workBar.cgColor, "the bar takes the sidebar's hue")
        s.user = nil
        #expect(label.isHidden)
        #expect(s.layer?.backgroundColor != desk.workBar.cgColor)
    }

    @Test func aChatsBarIsNeverColored() {
        #expect(strip(.session(.claude, tint: nil), user: nil).layer?.backgroundColor != desk.workBar.cgColor)
    }
}

/// Where a session runs, after its name: an amber "This Mac" chip, or a blue "Sandbox" one.
@MainActor
struct MacRunnerStripTests {
    private func find<T: NSView>(_ id: String, in view: NSView) -> T? {
        if view.accessibilityIdentifier() == id, let v = view as? T { return v }
        for sub in view.subviews { if let found: T = find(id, in: sub) { return found } }
        return nil
    }

    private func strip(width: CGFloat, runner: AgentRunner?) -> PaneStripView {
        let strip = PaneStripView(frame: NSRect(x: 0, y: 0, width: width, height: PaneStripView.height))
        strip.setName("Fix the printer")
        strip.runner = runner
        strip.layoutSubtreeIfNeeded()
        return strip
    }

    @Test func aMacSessionsStripSaysMacAfterItsName() throws {
        let s = strip(width: 720, runner: .mac)
        let chip: StripCrumb = try #require(find("pane-runs-on-mac", in: s))
        let name: NSView = try #require(find("pane-name", in: s))
        #expect(!chip.isHidden && !chip.label.isHidden)
        #expect(chip.label.stringValue == "This Mac")
        #expect(chip.convert(chip.bounds, to: s).minX >= name.convert(name.bounds, to: s).maxX, "after the name, before the controls")
    }

    @Test func narrowItKeepsJustTheLaptop() throws {
        let chip: StripCrumb = try #require(find("pane-runs-on-mac", in: strip(width: 300, runner: .mac)))
        #expect(!chip.isHidden && chip.label.isHidden)
    }

    @Test func aSandboxSessionSaysSandbox() throws {
        let s = strip(width: 720, runner: .sandbox)
        let mac: StripCrumb = try #require(find("pane-runs-on-mac", in: s))
        let box: StripCrumb = try #require(find("pane-runs-in-sandbox", in: s))
        #expect(mac.isHidden && !box.isHidden && box.label.stringValue == "Sandbox")
        s.runner = .mac
        s.layoutSubtreeIfNeeded()
        #expect(!mac.isHidden && box.isHidden, "moved, it says so")
    }

    @Test func anEmptyPaneSaysNeither() throws {
        let s = strip(width: 720, runner: nil)
        for id in ["pane-runs-on-mac", "pane-runs-in-sandbox"] {
            let chip: StripCrumb = try #require(find(id, in: s))
            #expect(chip.isHidden)
        }
    }
}

/// A canvas:// link in a chat's reply opens the board beside the chat, under
/// one title, as its Canvas button does: the board becomes the chat's.
@MainActor
final class CanvasLinkTests {
    private let root = URL.temporaryDirectory.appending(path: "canvas-link-\(UUID().uuidString)", directoryHint: .isDirectory)
    private let controller: WorkspaceController
    private let tree: PaneTreeController
    private let window: NSWindow
    private let chat: Session, other: Session

    private static func board(_ name: String, in root: URL, empty: Bool = false) throws -> URL {
        let folder = CanvasBoard.boardsFolder(root: root).appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let designs = empty ? "" : #"{"id":"home","title":"Home","designs":[{"id":"a","title":"A","file":"a.html","width":390,"height":844}]}"#
        try Data(#"{"title":"\#(name)","pages":[\#(designs)]}"#.utf8).write(to: folder.appending(path: CanvasBoard.fileName))
        return folder
    }

    init() throws {
        let root = root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var config = WorkspaceConfig(policy: MountPolicy(), configured: true)
        config.runner = .mac
        try config.save(root: root)
        let sessions = (0..<2).map { order in
            var session = Session(folderID: UUID(), agent: .claude, name: "", order: order, workdir: root.path, createdAt: .now)
            session.isChat = true
            return session
        }
        chat = sessions[0]
        other = sessions[1]
        let store = try WorkspaceStore.shared(root: root)
        controller = WorkspaceController(workspace: Workspace(rootURL: root, containerName: "canvas-link"), store: store)
        tree = PaneTreeController(controller: controller, restoresLayout: false)
        for session in sessions {   // chats that never start an agent
            let quiet = ChatSession(title: "Claude", containerName: MacAgent.placeName, workdir: root.path, home: "/nonexistent/home")
            quiet.macLaunch = MacAgent.Launch(executable: "/usr/bin/false", arguments: [], environment: [:], directory: root.path)
            tree.surfaces.chats[session.id] = ChatSessionView(session: quiet)
        }
        var state = store.state
        state.sessions = sessions
        store.setState(state, by: tree)
        window = NSWindow(contentRect: NSRect(x: -6000, y: 0, width: 1000, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = tree.view
        window.setContentSize(NSSize(width: 1000, height: 600))
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    /// Click a link to `board` in the chat's pane; whether it's the chat's app, beside it.
    private func click(_ board: URL) async throws -> Bool {
        defer {
            tree.forgetLayout()
            tree.teardown()
            controller.windowClosed()
            window.close()
        }
        controller.selection = .session(chat.id)
        let pane = try #require(tree.panes.first { $0.shownSession == chat.id })
        pane.onShowArtboard?(board, "a")
        #expect(tree.panes.contains { $0.shownBoard?.lastPathComponent == board.lastPathComponent }, "the board opens")
        window.layoutIfNeeded()
        return tree.panes.first { $0.boardOwner == chat.id }?.shownBoard?.lastPathComponent == board.lastPathComponent && tree.panes.count == 2
    }

    private func done() {
        tree.forgetLayout()
        tree.teardown()
        controller.windowClosed()
        window.close()
    }

    /// The canvases on screen, left to right.
    private var shown: [String] { tree.panes.compactMap { $0.shownBoard?.lastPathComponent } }

    /// ⌘F looks in the focused pane's chat, or the one the focused canvas is
    /// beside; an empty chat has nothing to find.
    @Test func findLooksInTheOpenChat() throws {
        defer { done() }
        #expect(controller.adoptBoard(try Self.board("one", in: root), for: chat.id))
        controller.selection = .session(chat.id)
        let view = try #require(tree.surfaces.chats[chat.id])
        #expect(tree.chatToSearch == nil, "nothing said yet")
        view.session.debugApply(["sessionUpdate": "agent_message_chunk", "messageId": "m1", "content": ["type": "text", "text": "Hello"]])
        #expect(tree.chatToSearch === view)
        tree.focus(try #require(tree.panes.first { $0.boardOwner == chat.id }))
        #expect(tree.chatToSearch === view, "from its canvas")
    }

    @Test func eachChatOpensOnItsOwnCanvases() throws {
        defer { done() }
        for name in ["one", "two"] { #expect(controller.adoptBoard(try Self.board(name, in: root), for: chat.id)) }
        #expect(controller.adoptBoard(try Self.board("three", in: root), for: other.id))
        controller.selection = .session(chat.id)
        #expect(shown == ["one"], "the first one opened with it; the second is a row")
        controller.openCanvas(CanvasRef(board: ".sandshell/canvas/two", page: "home"), in: chat.id, alone: false)
        #expect(shown == ["one", "two"], "ticked: beside the one open")
        #expect(tree.panes.map(\.shownSession) == [chat.id, nil, nil], "after the chat")

        controller.selection = .session(other.id)
        #expect(shown == ["three"], "another chat: its own, and none of the last one's")
        #expect(tree.panes.count == 2, "no column added or left")
        controller.selection = .session(chat.id)
        #expect(shown == ["one", "two"], "back: both again")
    }

    /// Another page of a board that's open: the same canvas goes there, no column added.
    @Test func aBoardIsOneCanvasPageToPage() throws {
        defer { done() }
        let folder = CanvasBoard.boardsFolder(root: root).appending(path: "pages", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let page = { (id: String) in #"{"id":"\#(id)","title":"\#(id)","designs":[{"id":"\#(id)-a","title":"A","file":"a.html","width":390,"height":844}]}"# }
        try Data(#"{"title":"Pages","pages":[\#(page("one")),\#(page("two"))]}"#.utf8).write(to: folder.appending(path: CanvasBoard.fileName))
        #expect(controller.adoptBoard(folder, for: chat.id))
        controller.selection = .session(chat.id)
        #expect(shown == ["pages"])
        let session = try #require(controller.session(id: chat.id))
        #expect(controller.canvasList(of: session).map(\.title) == ["Pages"], "one row for the board")
        controller.openCanvas(CanvasRef(board: ".sandshell/canvas/pages", page: "two"), in: chat.id, alone: false)
        #expect(shown == ["pages"] && tree.panes.count == 2, "the same canvas, on its other page")
        #expect(controller.shownCanvases(of: chat.id) == [CanvasRef(board: ".sandshell/canvas/pages", page: "two")])
    }

    @Test func choosingAChatFromACanvasKeepsTheChatsPlace() throws {
        defer { done() }
        #expect(controller.adoptBoard(try Self.board("one", in: root), for: chat.id))
        controller.selection = .session(chat.id)
        let canvas = try #require(tree.panes.first { $0.shownBoard != nil })
        tree.focus(canvas)
        #expect(controller.selection == .session(chat.id), "the canvas is the chat's: its row stays picked")
        #expect(tree.focused === canvas)
        controller.selection = .session(other.id)
        #expect(tree.panes.map(\.shownSession) == [other.id], "the other chat, with no canvas of its own, alone")
    }

    @Test func aCanvasClosesAloneAndTheLastIsPutAway() throws {
        defer { done() }
        for name in ["one", "two"] { #expect(controller.adoptBoard(try Self.board(name, in: root), for: chat.id)) }
        controller.selection = .session(chat.id)
        controller.openCanvas(CanvasRef(board: ".sandshell/canvas/two", page: "home"), in: chat.id, alone: false)
        tree.closeFromUser(try #require(tree.panes.first { $0.shownBoard?.lastPathComponent == "one" }))
        #expect(shown == ["two"])
        tree.closeFromUser(try #require(tree.panes.first { $0.shownBoard != nil }))
        #expect(shown.isEmpty && tree.panes.count == 1)
        tree.toggleApps(of: chat.id)
        #expect(shown == ["two"], "Show Apps brings back the last one")
        controller.openCanvas(CanvasRef(board: ".sandshell/canvas/one", page: "home"), in: chat.id, alone: true)
        #expect(shown == ["one"], "a click on a name shows only that one")
    }

    @Test func aBoardTheChatJustDrewIsARowNotAColumn() throws {
        defer { done() }
        controller.selection = .session(chat.id)
        #expect(controller.adoptBoard(try Self.board("drawn", in: root), for: chat.id, quietly: true))
        #expect(controller.session(id: chat.id)?.boards == [".sandshell/canvas/drawn"])
        #expect(shown.isEmpty, "nothing opens by itself")
        #expect(controller.canvasList(of: try #require(controller.session(id: chat.id))).map(\.title) == ["Home"], "its row")
        tree.toggleApps(of: chat.id)
        #expect(shown == ["drawn"])
    }

    // MARK: Browsers, which sit beside a chat as canvases do

    private static func browser(_ title: String, working: Bool = false) -> BrowserSummary {
        BrowserSummary(id: UUID(), title: title, address: "example.com", usedAt: .now, isWorking: working)
    }
    private var shownBrowsers: [UUID] { tree.panes.compactMap(\.shownBrowser) }

    @Test func eachChatOpensOnItsOwnBrowsers() {
        defer { done() }
        let mine = Self.browser("Mine"), theirs = Self.browser("Theirs")
        controller.setBrowsers([chat.id: [mine], other.id: [theirs]])
        controller.selection = .session(chat.id)
        #expect(shownBrowsers.isEmpty, "a row, till it's shown")
        controller.showBrowser(mine.id, in: chat.id)
        controller.showBrowser(theirs.id, in: other.id)
        #expect(shownBrowsers == [mine.id], "beside its chat; the other chat's waits for it")
        #expect(tree.panes.map(\.shownSession) == [chat.id, nil])
        controller.selection = .session(other.id)
        #expect(shownBrowsers == [theirs.id] && tree.panes.count == 2, "swapped in its place")
        controller.selection = .session(chat.id)
        #expect(shownBrowsers == [mine.id])
    }

    @Test func aBrowserTakesTheLastOnesPlaceNotTheCanvass() throws {
        defer { done() }
        #expect(controller.adoptBoard(try Self.board("one", in: root), for: chat.id))
        let first = Self.browser("First"), popup = Self.browser("Popup")
        controller.setBrowsers([chat.id: [first, popup]])
        controller.selection = .session(chat.id)
        controller.showBrowser(first.id, in: chat.id)
        #expect(shown == ["one"] && shownBrowsers == [first.id], "beside the canvas")
        controller.showBrowser(popup.id, in: chat.id)
        #expect(shown == ["one"] && shownBrowsers == [popup.id], "no pane for each page a page opens")
        controller.openCanvas(first.ref, in: chat.id, alone: false)
        #expect(Set(shownBrowsers) == [first.id, popup.id], "ticked: both")
    }

    @Test func aHiddenBrowserKeepsItsRowAndAClosedOneGoes() throws {
        defer { done() }
        let browser = Self.browser("Shop")
        controller.setBrowsers([chat.id: [browser]])
        controller.selection = .session(chat.id)
        controller.showBrowser(browser.id, in: chat.id)
        tree.closeFromUser(try #require(tree.panes.first { $0.shownBrowser != nil }))
        #expect(shownBrowsers.isEmpty && tree.panes.count == 1 && controller.browsers[chat.id] == [browser])
        controller.openCanvas(browser.ref, in: chat.id, alone: true)
        #expect(shownBrowsers == [browser.id])
        controller.setBrowsers([:])
        #expect(shownBrowsers.isEmpty && tree.panes.count == 1)
        #expect(controller.session(id: chat.id)?.openCanvases == [], "nothing left to bring back")
    }

    // MARK: The desk

    /// The chat with a canvas and two browsers: cards with the desk between
    /// them, as their rows' maps show them.
    @Test func appsAreCardsBesideTheirChat() throws {
        defer { done() }
        #expect(controller.adoptBoard(try Self.board("one", in: root), for: chat.id))
        let first = Self.browser("First"), second = Self.browser("Second")
        controller.setBrowsers([chat.id: [first, second]])
        controller.selection = .session(chat.id)
        controller.openCanvas(first.ref, in: chat.id, alone: false)
        controller.openCanvas(second.ref, in: chat.id, alone: false)
        window.layoutIfNeeded()
        let frames = tree.panes.map(tree.debugFrame), all = tree.view.bounds
        #expect(frames.count == 4)
        let (talk, top, left, right) = (frames[0], frames[1], frames[2], frames[3])
        #expect(talk.minX == DeskView.gap && top.minX - talk.maxX == DeskView.gap && all.maxX - top.maxX == DeskView.gap)
        #expect(talk.height == all.height - 2 * DeskView.gap, "the chat is as tall as the desk")
        #expect(top.minY - left.maxY == DeskView.gap && right.minX - left.maxX == DeskView.gap, "the later ones in a row under the first")
        #expect(abs(left.width - right.width) <= 1)
        let map = try #require(tree.position(of: second.ref, in: chat.id))
        #expect(map.minX > 0.6 && map.minY > 0.5 && map.maxX <= 1 && map.maxY <= 1)
        #expect(tree.position(of: second.ref, in: other.id) == nil)
    }

    /// A layout picked from an app's map: the cards move, and it holds as apps come and go.
    @Test func aPickedLayoutHoldsAsAppsComeAndGo() throws {
        defer { done() }
        let browsers = ["First", "Second", "Third"].map { Self.browser($0) }
        controller.setBrowsers([chat.id: browsers])
        controller.selection = .session(chat.id)
        func open(_ i: Int) { controller.openCanvas(browsers[i].ref, in: chat.id, alone: false); window.layoutIfNeeded() }
        func pane(_ i: Int?) throws -> TerminalStackController {
            let browser = i.map { browsers[$0].id }
            return try #require(tree.panes.first { browser == nil ? $0.shownSession == chat.id : $0.shownBrowser == browser })
        }
        func frame(_ i: Int?) throws -> NSRect { tree.debugFrame(try pane(i)) }
        #expect(tree.layoutMenuItems(ofSession: chat.id).isEmpty, "nothing to arrange")
        open(0); open(1)

        tree.arrange(ofSession: chat.id, as: DeskArrangement(layout: .chatBelow))
        window.layoutIfNeeded()
        #expect(try frame(nil).maxY < frame(0).minY && frame(0).minY == frame(1).minY && frame(0).maxX < frame(1).minX)
        open(2)
        #expect(try frame(2).minX > frame(1).maxX && frame(2).minY == frame(1).minY && frame(nil).maxY < frame(2).minY, "a third joins the row")

        tree.arrange(ofSession: chat.id, as: DeskArrangement(layout: .chatAbove))
        window.layoutIfNeeded()
        #expect(try frame(nil).minY > frame(0).maxY && frame(0).minY == frame(2).minY, "the apps under the chat")

        // The second one large, the chat and the others in a column on the right.
        tree.arrange(ofSession: chat.id, as: DeskArrangement(layout: .focus, chatTrailing: true), large: try pane(1))
        window.layoutIfNeeded()
        #expect(try frame(1).maxX < frame(nil).minX && frame(nil).minX == frame(0).minX && frame(0).minX == frame(2).minX)
        let items = tree.layoutMenuItems(for: browsers[1].ref, of: chat.id)
        #expect(items.filter { $0.state == .on }.map(\.title) == ["Large “Second”", "Chat on the Right"])
        controller.closeCanvas(browsers[0].ref, in: chat.id)
        window.layoutIfNeeded()
        #expect(tree.panes.count == 3)
        #expect(try frame(1).maxX < frame(nil).minX && frame(2).minX == frame(nil).minX, "the large one stays large")
        controller.closeCanvas(browsers[1].ref, in: chat.id)
        controller.closeCanvas(browsers[2].ref, in: chat.id)
        window.layoutIfNeeded()
        #expect(tree.panes.count == 1 && tree.arrangement?.layout == .focus)
    }

    // MARK: Dragged to a place

    /// The chat and two browsers, put where they're dropped; the third isn't up.
    private func desk() throws -> (chat: TerminalStackController, refs: [CanvasRef], frame: (Int?) throws -> NSRect) {
        let browsers = ["First", "Second", "Third"].map { Self.browser($0) }
        controller.setBrowsers([chat.id: browsers])
        controller.selection = .session(chat.id)
        for browser in browsers.prefix(2) { controller.openCanvas(browser.ref, in: chat.id, alone: false) }
        window.layoutIfNeeded()
        let talk = try #require(tree.panes.first { $0.shownSession == chat.id })
        return (talk, browsers.map(\.ref), { [tree, window] i in
            window.layoutIfNeeded()
            return tree.debugFrame(i == nil ? talk : try #require(tree.panes.first { $0.app?.ref == browsers[i!].ref }))
        })
    }
    private func pane(_ ref: CanvasRef) throws -> TerminalStackController { try #require(tree.panes.first { $0.app?.ref == ref }) }

    @Test func anAppGoesWhereItsDropped() throws {
        defer { done() }
        let (talk, refs, frame) = try desk()
        #expect(tree.zones(for: .app(refs[0], of: chat.id), on: try pane(refs[0])).isEmpty, "on itself: nowhere to go")
        #expect(tree.zones(for: .app(refs[0], of: chat.id), on: talk)[.middle] == "Swap")
        tree.place(.app(refs[1], of: chat.id), on: talk, .bottom)
        #expect(try frame(1).maxY < frame(nil).minY && frame(1).width == frame(nil).width, "under the chat")
        #expect(try frame(0).height > frame(nil).height, "the other one has its side to itself")
        #expect(tree.focused === (try pane(refs[1])))
        let wasAt = try frame(0)
        tree.place(.app(refs[0], of: chat.id), on: talk, .middle)
        #expect(try frame(nil) == wasAt, "they traded places")
    }

    @Test func anAppNotOnTheDeskComesUpWhereItsDropped() throws {
        defer { done() }
        let (talk, refs, frame) = try desk()
        #expect(tree.zones(for: .app(refs[2], of: chat.id), on: talk)[.middle] == nil, "never in place of its chat")
        let before = try frame(1)
        tree.place(.app(refs[2], of: chat.id), on: try pane(refs[1]), .leading)
        #expect(try frame(2).maxX < frame(1).minX && abs(frame(2).width - frame(1).width) <= 1 && frame(2).minX == before.minX, "half of that card's room")
        #expect(tree.panes.count == 4)
        tree.closeFromUser(try pane(refs[2]))
        #expect(tree.zones(for: .app(refs[2], of: chat.id), on: try pane(refs[0]))[.middle] == "Replace")
        let place = try frame(0)
        tree.place(.app(refs[2], of: chat.id), on: try pane(refs[0]), .middle)
        #expect(try frame(2) == place && tree.panes.count == 3)
        #expect(controller.shownCanvases(of: chat.id).contains { $0 == refs[0] } == false, "the one it replaced is put away")
    }

    /// Where you put things is where they are when you're back.
    @Test func itsPlaceIsKeptWhileYoureInAnotherChat() throws {
        defer { done() }
        let (talk, refs, frame) = try desk()
        tree.place(.app(refs[1], of: chat.id), on: talk, .top)
        let was = try [nil, 0, 1].map(frame)
        controller.selection = .session(other.id)
        window.layoutIfNeeded()
        #expect(tree.panes.count == 1)
        controller.selection = .session(chat.id)
        #expect(try [nil, 0, 1].map { i in
            let now = i == nil ? try #require(tree.panes.first { $0.shownSession == chat.id }) : try pane(refs[i!])
            window.layoutIfNeeded()
            return tree.debugFrame(now)
        } == was)
        tree.toggleApps(of: chat.id)
        tree.toggleApps(of: chat.id)
        window.layoutIfNeeded()
        #expect(tree.debugFrame(try pane(refs[1])) == was[2], "hidden and shown again, too")
    }

    @Test func aSessionGoesBesideAnAppOrInItsPlace() throws {
        defer { done() }
        let (_, refs, frame) = try desk()
        let place = try frame(0)
        tree.place(.session(other.id), on: try pane(refs[0]), .middle)
        window.layoutIfNeeded()
        let second = try #require(tree.panes.first { $0.shownSession == other.id })
        #expect(tree.debugFrame(second) == place)
        #expect(controller.shownCanvases(of: chat.id) == [refs[1]])
        tree.place(.session(other.id), on: try pane(refs[1]), .bottom)
        window.layoutIfNeeded()
        #expect(tree.debugFrame(second).maxY < (try frame(1)).minY, "it moved")
        #expect(tree.panes.compactMap(\.shownSession).count == 2)
    }

    @Test func theChatAndItsAppsAreNumbered() throws {
        defer { done() }
        let (_, refs, _) = try desk()
        #expect(tree.places.map(\.name) == ["Chat", "First", "Second", "Third"])
        #expect(tree.places.map(\.isUp) == [true, true, true, false])
        tree.toggle(place: 3)
        #expect(tree.places.map(\.isUp) == [true, true, true, true] && tree.focused.app?.ref == refs[2])
        tree.toggle(place: 3)
        #expect(tree.places.map(\.isUp) == [true, true, true, false])
        tree.toggle(place: 0)
        #expect(tree.focused.shownSession == chat.id && tree.panes.count == 3, "the chat only takes the focus")
        tree.toggle(place: 8)   // (there's no ninth)
    }

    @Test(arguments: [DeskItem.session(UUID()), .app(CanvasRef(browser: UUID()), of: UUID()), .app(CanvasRef(board: "b", page: "p"), of: UUID())])
    func whatsDraggedArrives(_ item: DeskItem) {
        defer { done() }
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.writeObjects([item.pasteboardItem])
        #expect(DeskItem(pasteboard) == item)
    }

    @Test func aPointOfACardIsInOneZone() {
        defer { done() }
        for (x, y, zone) in [(0.1, 0.5, DeskZone.leading), (0.9, 0.1, .trailing), (0.5, 0.1, .top), (0.5, 0.9, .bottom), (0.5, 0.5, .middle)] {
            #expect(DeskZone.at(CGPoint(x: x, y: y), hasMiddle: true) == zone)
        }
        #expect(DeskZone.at(CGPoint(x: 0.6, y: 0.5), hasMiddle: false) == .trailing, "no middle: the nearest edge")
    }

    // MARK: The desk's light and focus

    @Test func theLightIsBehindTheAppAnAgentIsUsing() throws {
        defer { done() }
        let idle = Self.browser("Shop")
        controller.setBrowsers([chat.id: [idle]])
        controller.selection = .session(chat.id)
        controller.showBrowser(idle.id, in: chat.id)
        window.layoutIfNeeded()
        let card = try #require(tree.panes.first { $0.shownBrowser != nil })
        tree.updateDesk()
        #expect(card.user == nil && tree.debugLight(card) == 0)
        let used = BrowserSummary(id: idle.id, title: "Shop", address: "example.com", usedAt: .now, isWorking: true)
        controller.setBrowsers([chat.id: [used]])
        #expect(card.user == AgentKind.claude.displayName && tree.debugLight(card) > 0)
        controller.setBrowsers([chat.id: [idle]])
        #expect(card.user == nil && tree.debugLight(card) == 0, "done: it goes")
    }

    @Test func anOpenAppTakesTheFocus() throws {
        defer { done() }
        let browser = Self.browser("Shop")
        controller.setBrowsers([chat.id: [browser]])
        controller.selection = .session(chat.id)
        #expect(!tree.focusApp(browser.ref, of: chat.id), "it isn't up")
        controller.showBrowser(browser.id, in: chat.id)
        #expect(tree.focusApp(browser.ref, of: chat.id))
        #expect(tree.focused.shownBrowser == browser.id && controller.selection == .session(chat.id))
        #expect(controller.session(id: chat.id)?.isDesign == false, "a color, but not a design session")
    }

    @Test func aBoardDrawnBesideABrowserOpensNothing() throws {
        defer { done() }
        let browser = Self.browser("Shop")
        controller.setBrowsers([chat.id: [browser]])
        controller.selection = .session(chat.id)
        controller.showBrowser(browser.id, in: chat.id)
        #expect(controller.adoptBoard(try Self.board("drawn", in: root), for: chat.id, quietly: true))
        #expect(shown.isEmpty && shownBrowsers == [browser.id])
        controller.openCanvas(CanvasRef(board: ".sandshell/canvas/drawn"), in: chat.id, alone: false)
        #expect(shown == ["drawn"] && shownBrowsers == [browser.id], "its row adds the canvas")
    }

    /// Nothing's on it yet, but it's open: it has a row to hide it and arrange it from.
    @Test func anEmptyCanvasHasARowWhileItsOpen() throws {
        defer { done() }
        let board = try Self.board("design", in: root, empty: true)
        #expect(controller.adoptBoard(board, for: chat.id))
        let session = try #require(controller.session(id: chat.id))
        #expect(controller.canvasList(of: session).map(\.title) == ["Canvas"])
    }

    /// Open… ▸ New Canvas, beside a browser: the blank one it already has
    /// (closed, so no row left to open it from), then a new one once that's drawn on.
    @Test func aNewCanvasOpensBesideTheOthers() throws {
        defer { done() }
        let browser = Self.browser("Shop")
        controller.setBrowsers([chat.id: [browser]])
        controller.selection = .session(chat.id)
        controller.showBrowser(browser.id, in: chat.id)
        tree.newCanvas(for: chat.id)
        #expect(shown == ["design"] && shownBrowsers == [browser.id])
        tree.closeFromUser(try #require(tree.panes.first { $0.shownBoard != nil }))
        #expect(shown.isEmpty && shownBrowsers == [browser.id])
        tree.newCanvas(for: chat.id)
        #expect(shown == ["design"] && controller.session(id: chat.id)?.boards.count == 1, "the same blank one")
        tree.newCanvas(for: chat.id)
        #expect(shown == ["design", "design-2"] && shownBrowsers == [browser.id], "that one's up: another")
        let made = try String(contentsOf: root.appending(path: ".sandshell/canvas/design-2/board.json"), encoding: .utf8)
        #expect(made.contains(#""session": "\#(chat.id.uuidString)""#), "its agent can tell it's its own")
    }

    /// Hide Apps takes a chat's canvases and browsers; Show Apps brings the same ones back.
    @Test func appsHideAndShowTogether() throws {
        defer { done() }
        #expect(controller.appsTitle(of: chat.id) == nil, "it has none")
        let browser = Self.browser("Shop")
        controller.setBrowsers([chat.id: [browser]])
        controller.selection = .session(chat.id)
        #expect(controller.appsTitle(of: chat.id) == "Show Apps")
        tree.toggleApps(of: chat.id)
        #expect(shownBrowsers == [browser.id], "never shown: the last one comes up")
        #expect(controller.adoptBoard(try Self.board("one", in: root), for: chat.id))
        controller.openCanvas(CanvasRef(board: ".sandshell/canvas/one"), in: chat.id, alone: false)
        #expect(controller.appsTitle(of: chat.id) == "Hide Apps")
        tree.toggleApps(of: chat.id)
        #expect(shown.isEmpty && shownBrowsers.isEmpty && controller.appsTitle(of: chat.id) == "Show Apps")
        tree.toggleApps(of: chat.id)
        #expect(shown == ["one"] && shownBrowsers == [browser.id])
    }

    /// Two boards' "Home" pages, and two browsers on one page, are told apart —
    /// by the same names on the cards as in the sidebar.
    @Test func noTwoAppsHaveOneName() throws {
        defer { done() }
        for name in ["first", "second"] { #expect(controller.adoptBoard(try Self.board(name, in: root), for: chat.id)) }
        let session = try #require(controller.session(id: chat.id))
        let listed = controller.canvasList(of: session)
        #expect(Set(listed.map(\.title)) == ["Home", "Home 2"])
        #expect(listed.first { $0.ref.board == session.boards[0] }?.title == "Home", "the first one keeps the plain name")
        for canvas in listed { #expect(controller.appName(canvas.ref, of: chat.id) == canvas.title) }
    }

    @Test func aCanvasOpenedFromTheMenuIsAGuest() throws {
        defer { done() }
        let board = try Self.board("loose", in: root)
        controller.selection = .session(chat.id)
        tree.presentBoard(board)
        #expect(shown == ["loose"])
        #expect(controller.session(id: chat.id)?.boards == [], "looked at, not the chat's")
        controller.selection = .session(other.id)
        #expect(shown.isEmpty, "it goes with the chat it was opened beside")
    }

    @Test func aLinkedBoardSharesTheChatsTitleAtOnce() async throws {
        let board = try Self.board("homepage", in: root)
        #expect(try await click(board))
        #expect(controller.session(id: chat.id)?.board == ".sandshell/canvas/homepage", "it's the chat's now")
    }

    @Test func itTakesThePlaceOfABoardStillEmpty() async throws {
        _ = try Self.board("design", in: root, empty: true)
        let board = try Self.board("homepage", in: root)
        #expect(controller.adoptBoard(CanvasBoard.boardsFolder(root: root).appending(path: "design"), for: chat.id))
        #expect(try await click(board))
        #expect(tree.panes.compactMap(\.shownBoard).count == 1, "the empty one isn't left open")
    }

    @Test func anotherChatsBoardStaysItsOwn() async throws {
        let board = try Self.board("homepage", in: root)
        #expect(controller.adoptBoard(board, for: other.id))
        #expect(try await click(board), "it opens beside the chat, a guest")
        #expect(controller.session(id: chat.id)?.boards == [] && controller.session(id: other.id)?.board == ".sandshell/canvas/homepage")
    }
}

/// The gaps between the cards, where you drag to resize them.
@MainActor
struct DeskGrabTests {
    @Test func aGapIsGrabbedAnywhereInItAndALittleBeside() throws {
        let split = DeskSplitController(), view = DeskSplitView()
        view.isVertical = true
        view.dividerStyle = .thin
        split.splitView = view
        for width in [300.0, 400, 300] {
            let part = NSViewController()
            part.view = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 600))
            let item = NSSplitViewItem(viewController: part)
            item.minimumThickness = 200
            split.addSplitViewItem(item)
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1002, height: 600), styleMask: [.titled], backing: .buffered, defer: true)
        window.contentViewController = split
        window.setContentSize(NSSize(width: 1002, height: 600))
        split.view.layoutSubtreeIfNeeded()
        let parts = view.arrangedSubviews
        func grabs(_ x: CGFloat) -> Bool { view.hitTest(view.convert(NSPoint(x: x, y: 300), to: view.superview)) === view }

        // Files: the gap ends at its card's edge.
        let files = parts[2].frame.minX
        let filesGap = stride(from: files - DeskView.gap - 3, through: files + 3, by: 1).filter { !grabs($0) }
        #expect(filesGap.isEmpty, "not grabbed at \(filesGap), Files starting at \(files)")
        #expect(!grabs(files - DeskView.gap - 8) && !grabs(files + 8))

        // The sidebar: the gap starts at its edge.
        let sidebar = parts[0].frame.maxX
        let sidebarGap = stride(from: sidebar - 3, through: sidebar + DeskView.gap + 3, by: 1).filter { !grabs($0) }
        #expect(sidebarGap.isEmpty, "not grabbed at \(sidebarGap), the sidebar ending at \(sidebar)")
        #expect(!grabs(sidebar - 8) && !grabs(sidebar + DeskView.gap + 8))
    }
}
