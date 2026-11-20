import AppKit
import Testing
@testable import Sandshell

/// The pane strip's condensing rule (`PaneStripCondensing`), by the strip's
/// own width: the name always; the branch chip beside it from 360 pt (under
/// that it's in ⋯ only).
struct PaneStripCondensingTests {
    typealias Rule = PaneStripCondensing

    @Test("Each width spells out what the rule says", arguments: [
        (1100, true), (600, true), (361, true), (360, true), (359, false), (200, false),
    ] as [(CGFloat, Bool)])
    func condensing(width: CGFloat, branch: Bool) {
        #expect(Rule(width: width) == Rule(branch: branch))
    }

    @Test(.tags(.edgeCase), arguments: [0, -20] as [CGFloat])
    func noWidthHasNoChip(width: CGFloat) {
        #expect(Rule(width: width) == Rule(branch: false))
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

/// Where a design session's chat meets its board: side by side across a
/// divider, tops level (one strip line), or not a pair.
struct DesignSeamTests {
    let chat = NSRect(x: 0, y: 0, width: 500, height: 700)

    @Test func sideBySideMeetAtTheDivider() throws {
        let seam = try #require(PaneTreeController.seam(between: chat, and: NSRect(x: 501, y: 0, width: 400, height: 700)))
        #expect(seam.x == 500.5)
        #expect(seam.top == 700)
        #expect(seam.bottom == 0)
    }

    @Test func theBoardOnTheLeftToo() throws {
        let board = NSRect(x: 0, y: 0, width: 300, height: 700)
        let right = NSRect(x: 301, y: 100, width: 500, height: 600)
        let seam = try #require(PaneTreeController.seam(between: right, and: board))
        #expect(seam.x == 300.5)
        #expect(seam.bottom == 100, "the span they share")
    }

    @Test(arguments: [
        NSRect(x: 0, y: 701, width: 500, height: 300),   // stacked
        NSRect(x: 520, y: 0, width: 400, height: 700),   // a pane between
        NSRect(x: 501, y: 0, width: 400, height: 650),   // tops not level
    ])
    func otherwiseNotAPair(board: NSRect) {
        #expect(PaneTreeController.seam(between: chat, and: board) == nil)
    }
}

/// The strip's Design button: none on a board's pane; grey until the
/// session is a design; then its color, held while the board shows.
@MainActor
struct DesignToggleTests {
    @Test func saysWhereTheBoardIs() {
        let strip = PaneStripView()
        #expect(strip.designButton.isHidden, "no session, no button")
        strip.designToggle = .off
        #expect(!strip.designButton.isHidden)
        #expect(strip.designButton.accessibilityValue() as? String == "off")
        strip.designToggle = .on(DesignColor.teal.color, shown: true)
        #expect(strip.designButton.accessibilityValue() as? String == "board shown")
        #expect(strip.designButton.contentTintColor == DesignColor.teal.color)
        strip.designToggle = .on(DesignColor.teal.color, shown: false)
        #expect(strip.designButton.accessibilityValue() as? String == "board put away")
        strip.designToggle = nil
        #expect(strip.designButton.isHidden)
    }
}

/// A chat's canvas beside it: its strip is the canvas's half of one title.
@MainActor
struct PairedCanvasStripTests {
    private func find<T: NSView>(_ id: String, in view: NSView) -> T? {
        if view.accessibilityIdentifier() == id, let v = view as? T { return v }
        for sub in view.subviews { if let found: T = find(id, in: sub) { return found } }
        return nil
    }

    private func strip(width: CGFloat, canvas: String?) -> PaneStripView {
        let strip = PaneStripView(frame: NSRect(x: 0, y: 0, width: width, height: PaneStripView.height))
        strip.setName("Design 6")
        strip.pairedCanvas = canvas
        strip.layoutSubtreeIfNeeded()
        return strip
    }

    @Test func itSaysCanvasAndSpellsOutItsActions() throws {
        let s = strip(width: 720, canvas: "Canvas · Connections")
        let label: NSTextField = try #require(find("pane-canvas-label", in: s))
        #expect(label.stringValue.hasPrefix("Canvas · Connections"), "the page it shows, a menu of the pages")
        #expect(!label.isHidden)
        let hide: NSButton = try #require(find("pane-canvas-hide", in: s))
        let full: NSButton = try #require(find("pane-canvas-fullscreen", in: s))
        #expect(!hide.isHidden && !full.isHidden)
        #expect(hide.title == "Hide Canvas" && full.title == "Fullscreen Canvas")
        #expect(hide.imagePosition != .imageOnly, "worded while there's room")
        #expect(full.frame.maxX <= hide.frame.minX, "Hide Canvas last")
        let name: NSView = try #require(find("pane-name", in: s))
        #expect(name.isHiddenOrHasHiddenAncestor, "no name of its own: the chat's strip has it")
    }

    @Test func anEmptyCanvasSaysJustCanvas() throws {
        let label: NSTextField = try #require(find("pane-canvas-label", in: strip(width: 720, canvas: "Canvas")))
        #expect(label.stringValue == "Canvas", "no pages: no menu, no chevron")
    }

    @Test func narrowItKeepsTheButtonsAsIcons() throws {
        let s = strip(width: 190, canvas: "Canvas · Connections")
        let hide: NSButton = try #require(find("pane-canvas-hide", in: s))
        #expect(!hide.isHidden && hide.imagePosition == .imageOnly)
        #expect(hide.frame.minX >= 0)
    }

    @Test func notPairedItsAnOrdinaryStrip() throws {
        let s = strip(width: 720, canvas: nil)
        let hide: NSButton = try #require(find("pane-canvas-hide", in: s))
        #expect(hide.isHidden)
        let name: NSView = try #require(find("pane-name", in: s))
        #expect(!name.isHiddenOrHasHiddenAncestor)
    }
}

/// A session on the Mac runner: an amber "Mac" chip before its name.
@MainActor
struct MacRunnerStripTests {
    private func find<T: NSView>(_ id: String, in view: NSView) -> T? {
        if view.accessibilityIdentifier() == id, let v = view as? T { return v }
        for sub in view.subviews { if let found: T = find(id, in: sub) { return found } }
        return nil
    }

    private func strip(width: CGFloat, onMac: Bool) -> PaneStripView {
        let strip = PaneStripView(frame: NSRect(x: 0, y: 0, width: width, height: PaneStripView.height))
        strip.setName("Fix the printer")
        strip.runsOnMac = onMac
        strip.layoutSubtreeIfNeeded()
        return strip
    }

    @Test func aMacSessionsStripSaysMacBeforeItsName() throws {
        let s = strip(width: 720, onMac: true)
        let chip: StripCrumb = try #require(find("pane-runs-on-mac", in: s))
        let name: NSView = try #require(find("pane-name", in: s))
        #expect(!chip.isHidden && !chip.label.isHidden)
        #expect(chip.label.stringValue == "Mac")
        #expect(chip.convert(chip.bounds, to: s).maxX <= name.convert(name.bounds, to: s).minX, "before the name")
    }

    @Test func narrowItKeepsJustTheLaptop() throws {
        let chip: StripCrumb = try #require(find("pane-runs-on-mac", in: strip(width: 300, onMac: true)))
        #expect(!chip.isHidden && chip.label.isHidden)
    }

    @Test func aSandboxSessionHasNoChip() throws {
        let s = strip(width: 720, onMac: false)
        let chip: StripCrumb = try #require(find("pane-runs-on-mac", in: s))
        #expect(chip.isHidden)
        s.runsOnMac = true
        s.layoutSubtreeIfNeeded()
        #expect(!chip.isHidden, "switched on, it shows")
    }
}
