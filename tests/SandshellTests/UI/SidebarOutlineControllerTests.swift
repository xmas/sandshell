import AppKit
import SwiftUI
import Foundation
import Testing
@testable import Sandshell

/// The sidebar's row logic (Sandshell/UI/SidebarOutlineController.swift): what
/// stays picked across a reload, which session the detail shows for a
/// selection, where a file drop lands, when subagent changes redraw it, and
/// what the filter matches.
struct SidebarOutlineControllerTests {}

/// Three sessions; A has two subagents, B a workflow:
/// 0 A, 1 a1, 2 a2, 3 B, 4 B's workflow, 5 C.
enum SidebarFixture {
    typealias Row = SidebarListController.Row

    enum Name: String, CaseIterable, Sendable {
        case a, b, c
        var id: UUID {
            switch self {
            case .a: UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!
            case .b: UUID(uuidString: "00000000-0000-0000-0000-00000000000B")!
            case .c: UUID(uuidString: "00000000-0000-0000-0000-00000000000C")!
            }
        }
    }

    static let epoch = Date(timeIntervalSince1970: 1_700_000_000)

    static func subagent(_ id: String, of session: Name, state: SubagentInfo.State = .running,
                         lastWrite: Date = epoch) -> SubagentInfo {
        SubagentInfo(id: id, sessionID: session.id, title: "Explore \(id)", agentType: "Explore",
                     transcript: URL(filePath: "/nonexistent/session/subagents/agent-\(id).jsonl"),
                     startedAt: epoch, lastWrite: lastWrite, state: state)
    }

    static func workflow(_ id: String, tokens: Int = 0) -> WorkflowRun {
        WorkflowRun(id: id, dir: URL(filePath: "/nonexistent/session/subagents/workflows/\(id)"), name: "Review",
                    summary: nil, phases: [],
                    agents: [.init(id: "w1", label: "Reviewer", phase: nil, model: nil, tokens: tokens,
                                   startedAt: epoch, lastWrite: epoch, state: .running)],
                    startedAt: epoch, lastWrite: epoch)
    }

    static let rows: [Row] = [
        .session(Name.a.id), .subagent(subagent("a1", of: .a)), .subagent(subagent("a2", of: .a)),
        .session(Name.b.id), .workflow(Name.b.id, workflow("wf_1")),
        .session(Name.c.id),
    ]
}

// MARK: - Row

extension SidebarOutlineControllerTests {
    struct RowIdentity {
        typealias Row = SidebarListController.Row

        @Test func eachRowBelongsToItsSession() {
            #expect(SidebarFixture.rows.map(\.sessionID) == [.a, .a, .a, .b, .b, .c].map(\SidebarFixture.Name.id))
        }

        @Test func aSubagentKeepsItsIdentityWhateverItShows() {
            let running = SidebarFixture.subagent("a1", of: .a)
            let finished = SidebarFixture.subagent("a1", of: .a, state: .done,
                                                   lastWrite: SidebarFixture.epoch.addingTimeInterval(60))
            #expect(Row.subagent(running) != Row.subagent(finished))
            #expect(Row.subagent(running).id == Row.subagent(finished).id)
        }

        @Test func aWorkflowKeepsItsIdentityWhateverItShows() {
            let session = SidebarFixture.Name.b.id
            let before = Row.workflow(session, SidebarFixture.workflow("wf_1"))
            let after = Row.workflow(session, SidebarFixture.workflow("wf_1", tokens: 5_000))
            #expect(before != after)
            #expect(before.id == after.id)
        }

        @Test func sameSubagentIDUnderAnotherSessionIsAnotherRow() {
            let mine = Row.subagent(SidebarFixture.subagent("x", of: .a))
            let theirs = Row.subagent(SidebarFixture.subagent("x", of: .b))
            #expect(mine.id != theirs.id)
        }
    }
}

// MARK: - rowsToSelect(keeping:shown:in:)

extension SidebarOutlineControllerTests {
    struct RestoringTheSelection {
        typealias Row = SidebarListController.Row
        typealias Name = SidebarFixture.Name

        private func select(_ picked: [Row], shown: Name?, in rows: [Row] = SidebarFixture.rows) -> IndexSet {
            SidebarListController.rowsToSelect(keeping: Set(picked.map(\.id)), shown: shown?.id, in: rows)
        }

        @Test func aPickedSessionIsFoundWhereverItMoved() {
            // B was row 1 of [A, B]; A's new subagents push it down.
            #expect(select([.session(Name.b.id)], shown: .b) == [3])
        }

        @Test func aPickedSubagentStaysPickedNotTheRowNowAtItsIndex() {
            // a2 was row 1 before a1 started above it.
            let picked = Row.subagent(SidebarFixture.subagent("a2", of: .a))
            #expect(select([picked], shown: .a) == [2])
        }

        @Test func aPickedSubagentIsFoundAfterItsStateChanges() {
            let wasRunning = Row.subagent(SidebarFixture.subagent("a1", of: .a))
            var rows = SidebarFixture.rows
            rows[1] = .subagent(SidebarFixture.subagent("a1", of: .a, state: .done,
                                                        lastWrite: SidebarFixture.epoch.addingTimeInterval(90)))
            #expect(select([wasRunning], shown: .a, in: rows) == [1])
        }

        @Test func aMultipleSelectionIsKept() {
            #expect(select([.session(Name.b.id), .session(Name.c.id)], shown: .c) == [3, 5])
        }

        @Test func whatIsGoneDropsOutOfAMultipleSelection() {
            let gone = Row.session(UUID())
            #expect(select([gone, .session(Name.a.id), .session(Name.c.id)], shown: .a) == [0, 5])
        }

        @Test(.tags(.edgeCase))
        func whenThePickedRowsAreGoneTheShownSessionIsPicked() {
            let gone = Row.subagent(SidebarFixture.subagent("gone", of: .a))
            #expect(select([gone], shown: .a) == [0])
        }

        @Test(.tags(.edgeCase))
        func thePickedRowsMustIncludeTheShownSession() {
            #expect(select([.session(Name.b.id)], shown: .c) == [5], "else the list and the detail disagree")
        }

        @Test func nothingPickedPicksTheShownSession() {
            #expect(select([], shown: .b) == [3])
        }

        @Test(.tags(.edgeCase))
        func noShownSessionPicksNothing() {
            #expect(select([.session(Name.b.id)], shown: nil).isEmpty)
        }

        @Test(.tags(.edgeCase))
        func aShownSessionTheFilterHidesPicksNothing() {
            let rows = SidebarFixture.rows.filter { $0.sessionID != Name.b.id }
            #expect(select([.session(Name.b.id)], shown: .b, in: rows).isEmpty)
        }
    }
}

// MARK: - shownSession(picked:last:clicked:shown:in:)

extension SidebarOutlineControllerTests {
    struct ShownSession {
        struct Case: Sendable, CustomTestStringConvertible {
            let testDescription: String
            let picked: [Int]
            let last: Int
            /// The row a plain or ⌘-click is on (nil: a key, or a ⇧-click).
            let clicked: Int?
            let shown: SidebarFixture.Name?
            let expected: SidebarFixture.Name?
        }

        @Test(arguments: [
            Case(testDescription: "a click on a session row", picked: [3], last: 3, clicked: 3, shown: .a, expected: .b),
            Case(testDescription: "an arrow key onto a session row", picked: [3], last: 3, clicked: nil, shown: .a, expected: .b),
            Case(testDescription: "a subagent row shows its session", picked: [1], last: 1, clicked: 1, shown: .b, expected: .a),
            Case(testDescription: "a workflow row shows its session", picked: [4], last: 4, clicked: 4, shown: .a, expected: .b),
            Case(testDescription: "⌘-click follows the row it picks", picked: [0, 5], last: 5, clicked: 5, shown: .a, expected: .c),
            Case(testDescription: "⌘-click on a subagent row shows its session", picked: [2, 3, 5], last: 2, clicked: 2,
                 shown: .c, expected: .a),
            Case(testDescription: "⌘-click that unpicks another row keeps the shown session", picked: [0, 3], last: 3,
                 clicked: 5, shown: .a, expected: .a),
            Case(testDescription: "⌘-click that unpicks the shown session follows the last row", picked: [3, 5], last: 5,
                 clicked: 0, shown: .a, expected: .c),
            Case(testDescription: "⌘A keeps the shown session", picked: [0, 1, 2, 3, 4, 5], last: 5, clicked: nil,
                 shown: .a, expected: .a),
            Case(testDescription: "⌘A with a subagent row last keeps the shown session", picked: [0, 1, 2], last: 2,
                 clicked: nil, shown: .a, expected: .a),
            Case(testDescription: "⇧-extension over subagent rows keeps the shown session", picked: [0, 1, 2, 3, 4, 5], last: 0,
                 clicked: nil, shown: .c, expected: .c),
            Case(testDescription: "⇧-extension within a session's subagents keeps it", picked: [1, 2], last: 2, clicked: nil,
                 shown: .a, expected: .a),
            Case(testDescription: "⇧-extension that leaves the shown session follows the last row", picked: [3, 4, 5], last: 5,
                 clicked: nil, shown: .a, expected: .c),
            Case(testDescription: "nothing shown follows the last row", picked: [0, 3], last: 3, clicked: nil, shown: nil,
                 expected: .b),
            Case(testDescription: "nothing picked", picked: [], last: -1, clicked: nil, shown: .a, expected: nil),
        ])
        func detailFollows(_ testCase: Case) {
            let shown = SidebarListController.shownSession(picked: IndexSet(testCase.picked), last: testCase.last,
                                                           clicked: testCase.clicked, shown: testCase.shown?.id,
                                                           in: SidebarFixture.rows)
            #expect(shown == testCase.expected?.id)
        }
    }
}

// MARK: - dropRow(proposed:between:pointer:in:)

extension SidebarOutlineControllerTests {
    struct DropTarget {
        struct Case: Sendable, CustomTestStringConvertible {
            let testDescription: String
            let proposed: Int
            let between: Bool
            /// The row under the pointer (-1: none).
            let pointer: Int
            let expected: Int
        }

        @Test(arguments: [
            Case(testDescription: "on a session row", proposed: 3, between: false, pointer: 3, expected: 3),
            Case(testDescription: "on a subagent row: its session", proposed: 2, between: false, pointer: 2, expected: 0),
            Case(testDescription: "on a workflow row: its session", proposed: 4, between: false, pointer: 4, expected: 3),
            Case(testDescription: "a session row's lower edge", proposed: 4, between: true, pointer: 3, expected: 3),
            Case(testDescription: "a session row's upper edge", proposed: 3, between: true, pointer: 3, expected: 3),
            Case(testDescription: "the last subagent's lower edge: its session, not the next", proposed: 3, between: true,
                 pointer: 2, expected: 0),
            Case(testDescription: "a workflow row's lower edge: its session, not the next", proposed: 5, between: true,
                 pointer: 4, expected: 3),
            Case(testDescription: "below the last row", proposed: 6, between: true, pointer: -1, expected: 5),
            Case(testDescription: "in a gap no row claims: the row above it", proposed: 3, between: true, pointer: -1, expected: 0),
        ])
        func landsOnTheSessionUnderThePointer(_ testCase: Case) {
            let row = SidebarListController.dropRow(proposed: testCase.proposed, between: testCase.between,
                                                    pointer: testCase.pointer, in: SidebarFixture.rows)
            #expect(row == testCase.expected)
        }

        @Test(.tags(.edgeCase))
        func anEmptyListHasNoRowToDropOn() {
            #expect(SidebarListController.dropRow(proposed: 0, between: true, pointer: -1, in: []) == -1)
        }
    }
}

// MARK: - SubagentInfo.asShown

extension SidebarOutlineControllerTests {
    struct SubagentAsShown {
        @Test(arguments: [
            (SubagentInfo.State.running, true),
            (SubagentInfo.State.done, false),
            (SubagentInfo.State.failed, false),
            (SubagentInfo.State.stopped, false),
        ])
        func aNewWriteChangesTheRowUnlessItsRunning(state: SubagentInfo.State, looksTheSame: Bool) {
            let before = SidebarFixture.subagent("a1", of: .a, state: state)
            let after = SidebarFixture.subagent("a1", of: .a, state: state, lastWrite: SidebarFixture.epoch.addingTimeInterval(3))
            #expect((before.asShown == after.asShown) == looksTheSame)
        }

        @Test func finishingChangesTheRow() {
            let running = SidebarFixture.subagent("a1", of: .a)
            let done = SidebarFixture.subagent("a1", of: .a, state: .done)
            #expect(running.asShown != done.asShown)
        }

        @Test func everythingElseIsKept() {
            let shown = SidebarFixture.subagent("a1", of: .a).asShown
            #expect(shown.id == "a1")
            #expect(shown.title == "Explore a1")
            #expect(shown.state == .running)
            #expect(shown.startedAt == SidebarFixture.epoch)
        }
    }
}

// MARK: - WorkflowRun.asShown

extension SidebarOutlineControllerTests {
    struct WorkflowAsShown {
        private static let phases: [WorkflowRun.Phase] = [.init(title: "Review", detail: nil), .init(title: "Fix", detail: nil)]

        private static func agent(_ id: String, phase: String = "Review", state: WorkflowRun.Agent.State = .running,
                                  tokens: Int = 1_000, model: String? = "opus", lastWrite: Date = SidebarFixture.epoch)
            -> WorkflowRun.Agent {
            .init(id: id, label: "Agent \(id)", phase: phase, model: model, tokens: tokens,
                  startedAt: SidebarFixture.epoch, lastWrite: lastWrite, state: state)
        }

        private static func run(_ agents: [WorkflowRun.Agent], lastWrite: Date = SidebarFixture.epoch) -> WorkflowRun {
            WorkflowRun(id: "wf_1", dir: URL(filePath: "/nonexistent/session/subagents/workflows/wf_1"), name: "Review",
                        summary: "Review the branch", phases: phases, agents: agents,
                        startedAt: SidebarFixture.epoch, lastWrite: lastWrite)
        }

        @Test func whatARunningRunsAgentsWriteDoesNotChangeTheRow() {
            let later = SidebarFixture.epoch.addingTimeInterval(3)
            let before = Self.run([Self.agent("w1"), Self.agent("w2", state: .done)])
            let after = Self.run([Self.agent("w1", tokens: 48_000, model: "sonnet", lastWrite: later),
                                  Self.agent("w2", state: .done)], lastWrite: later)
            #expect(before != after)
            #expect(before.asShown == after.asShown)
        }

        @Test func anAgentFinishingChangesTheRow() {
            let before = Self.run([Self.agent("w1"), Self.agent("w2")])
            let after = Self.run([Self.agent("w1", state: .done), Self.agent("w2")])
            #expect(before.asShown != after.asShown, "the phase's done count moves")
        }

        @Test func aNewAgentChangesTheRow() {
            let before = Self.run([Self.agent("w1")])
            let after = Self.run([Self.agent("w1"), Self.agent("w2", phase: "Fix")])
            #expect(before.asShown != after.asShown)
        }

        @Test func aSettledRunsLastWriteChangesTheRow() {
            let before = Self.run([Self.agent("w1", state: .done)])
            let after = Self.run([Self.agent("w1", state: .done)], lastWrite: SidebarFixture.epoch.addingTimeInterval(60))
            #expect(before.asShown != after.asShown, "it says when it finished")
        }

        @Test func whatTheRowShowsIsKept() {
            let original = Self.run([Self.agent("w1", state: .done), Self.agent("w2", phase: "Fix")])
            let shown = original.asShown
            #expect(shown.id == original.id)
            #expect(shown.name == original.name)
            #expect(shown.summary == original.summary)
            #expect(shown.startedAt == original.startedAt)
            #expect(shown.agents.count == 2)
            #expect(shown.agentsSettled == original.agentsSettled)
            #expect(shown.phases.map { shown.progress(of: $0) }.map { [$0.done, $0.total] }
                    == original.phases.map { original.progress(of: $0) }.map { [$0.done, $0.total] })
        }
    }
}

// MARK: - matches(_:in:)

extension SidebarOutlineControllerTests {
    struct Filter {
        struct Case: Sendable, CustomTestStringConvertible {
            let testDescription: String
            let query: String
            /// Name, agent, folder label (nil when there is none).
            let fields: [String?]
            let expected: Bool
        }

        @Test(arguments: [
            Case(testDescription: "the session's name", query: "deploy", fields: ["Fix the deploy", "Claude", nil],
                 expected: true),
            Case(testDescription: "the agent", query: "codex", fields: ["Fix the deploy", "Codex", nil], expected: true),
            Case(testDescription: "the folder", query: "web", fields: ["Fix the deploy", "Claude", "webapp"], expected: true),
            Case(testDescription: "case is ignored", query: "DEPLOY", fields: ["Fix the deploy", "Claude", nil],
                 expected: true),
            Case(testDescription: "accents are ignored", query: "cafe", fields: ["Café menu", "Claude", nil], expected: true),
            Case(testDescription: "accents in the query are ignored", query: "Café", fields: ["cafe menu", "Claude", nil],
                 expected: true),
            Case(testDescription: "nothing contains it", query: "zebra", fields: ["Fix the deploy", "Claude", "webapp"],
                 expected: false),
            Case(testDescription: "a missing field matches nothing", query: "nil",
                 fields: ["Fix the deploy", "Claude", nil], expected: false),
        ])
        func matchesAnyField(_ testCase: Case) {
            #expect(SidebarListController.matches(testCase.query, in: testCase.fields) == testCase.expected)
        }

        @Test(.tags(.edgeCase))
        func anEmptyQueryMatchesEverySession() {
            #expect(SidebarListController.matches("", in: ["Fix the deploy", "Claude", nil]))
            #expect(SidebarListController.matches("", in: []), "even one with nothing to match")
        }
    }
}

/// A chat's canvases, as rows under it.
@MainActor
struct SidebarCanvasRowTests {
    private let chat = UUID()
    private let canvases = (1...6).map {
        CanvasSummary(ref: CanvasRef(board: "b", page: "p\($0)"), title: "Canvas \($0)", options: $0, chosen: nil, updated: nil)
    }

    private func shown(open: [String], all: Bool = false) -> [String] {
        SidebarListController.canvasRows(of: chat, canvases, open: open.map { CanvasRef(board: "b", page: $0) }, all: all).map {
            switch $0 {
            case .canvas(_, let canvas): canvas.ref.page ?? "-"
            case .moreCanvases(_, let hidden): "+\(hidden)"
            default: "?"
            }
        }
    }

    @Test func theLastFewAndAnyOpenAreListed() {
        #expect(shown(open: []) == ["p1", "p2", "p3", "+3"])
        #expect(shown(open: ["p5"]) == ["p1", "p2", "p3", "p5", "+2"], "an open one always has its row")
        #expect(shown(open: [], all: true) == ["p1", "p2", "p3", "p4", "p5", "p6", "+0"], "then Show fewer")
    }

    @Test func aRowIsTheSameCanvasWhateverItSays() {
        var changed = canvases[0]
        changed = CanvasSummary(ref: changed.ref, title: "Renamed", options: 9, chosen: "B", updated: .now)
        #expect(SidebarListController.Row.canvas(chat, canvases[0]).id == SidebarListController.Row.canvas(chat, changed).id)
        #expect(SidebarListController.Row.canvas(chat, changed).sessionID == chat)
    }

    @Test func aRowSaysWhoIsUsingItAndWhere() {
        let palette = SidebarPalette(DeskColors(sidebarHex: "2B3550", dark: true))
        var app = SidebarApp(canvases[1], tint: nil, isOpen: true, user: "Claude", position: CGRect(x: 0.4, y: 0, width: 0.6, height: 1))
        let cell = SidebarAppCellView(app, palette: palette)
        var closed = false
        cell.onClose = { closed = true }
        #expect(cell.debugText == "Canvas 2" && cell.debugIsBold, "open: bold")
        #expect(app.tip?.hasPrefix("Canvas 2: 2 options\nClaude is using it\nClick to go to it") == true)
        cell.debugClose()
        #expect(closed)
        (app.user, app.isOpen, app.position) = (nil, false, nil)
        cell.show(app)
        #expect(cell.debugText == "Canvas 2" && !cell.debugIsBold)
        #expect(app.tip?.contains("Click to show it beside the chat") == true)
    }

    @Test func aRowsMarkIsADotOrASpinnerAndItsNoteFollowsItsName() {
        var app = SidebarApp(canvases[0], tint: nil, isOpen: false, user: nil, position: nil)
        let cell = SidebarAppCellView(app, palette: SidebarPalette(DeskColors(sidebarHex: "2B3550", dark: true)))
        #expect(cell.debugMarks == (false, false))
        (app.mark, app.note) = (.new, "4m")
        cell.show(app)
        #expect(cell.debugMarks == (true, false))
        #expect(cell.debugText == "Canvas 1  4m")
        #expect(app.tip?.contains("Changed since you last went to it") == true)
        (app.mark, app.note) = (.working, "")
        cell.show(app)
        #expect(cell.debugMarks == (false, true))
    }

    @Test(arguments: [(Bool?.none, false, false, true), (nil, true, false, false), (nil, false, true, false),
                      (true, true, true, true), (false, false, false, false)])
    func onlyThePersonFoldsAName(_ chosen: Bool?, opened: Bool, hasApps: Bool, folded: Bool) {
        #expect(SidebarListController.isFolded(chosen, opened: opened, hasApps: hasApps) == folded)
    }

    /// One row is filled: where you are, or the one picked while nothing else says so.
    @Test func onlyWhereYouAreIsFilled() {
        let palette = SidebarPalette(DeskColors(sidebarHex: "2B3550", dark: true)), row = SidebarRowView(palette: palette)
        #expect(row.currentFill == nil)
        row.isHere = true
        #expect(row.currentFill == palette.selectedFill)
        (row.isHere, row.isSelected, row.fillsWhenSelected) = (false, true, false)
        #expect(row.currentFill == nil, "its chat, or an app under it, is filled")
        row.fillsWhenSelected = true
        #expect(row.currentFill == palette.selectedFill)
    }
}

/// The list (`SidebarListController.listedRows`): the account shown's chats
/// and no folder (the window is one); a search lists every account's.
struct SidebarListedRowsTests {
    typealias Row = SidebarListController.Row
    private let a = UUID(), b = UUID(), c = UUID()

    private func rows(_ accounts: [(place: AgentPlace, sessions: [UUID])], shown: AgentPlace = .sandbox, searching: Bool = false) -> [Row] {
        SidebarListController.listedRows(accounts, shown: shown, searching: searching) { [.session($0)] }
    }

    @Test func onlyTheAccountShownIsListed() {
        let accounts: [(place: AgentPlace, sessions: [UUID])] = [(.sandbox, [a, b]), (.mac, [c])]
        #expect(rows(accounts) == [.session(a), .session(b)])
        #expect(rows(accounts, shown: .mac) == [.session(c)])
    }

    @Test func anEmptyAccountListsNothing() {
        #expect(rows([(.sandbox, [a]), (.mac, [])], shown: .mac).isEmpty)
    }

    @Test func searchingListsEveryAccountWithAMatch() {
        #expect(rows([(.sandbox, [a]), (.mac, [c])], searching: true)
                == [.account(.sandbox), .session(a), .account(.mac), .session(c)])
        #expect(rows([(.sandbox, []), (.mac, [c])], searching: true) == [.account(.mac), .session(c)])
        #expect(rows([(.sandbox, [a])], searching: true) == [.session(a)], "one account: no need to name it")
    }

    @Test func aDropOnAHeadingOrPastTheLastSessionGoesToASession() {
        let r = rows([(.sandbox, [a]), (.mac, [b])], searching: true)
        func drop(_ row: Int) -> Int { SidebarListController.dropRow(proposed: row, between: false, pointer: row, in: r) }
        #expect(drop(0) == 1 && drop(2) == 3 && drop(4) == 3)
    }

    /// a, its chat, its fork b and that one's chat; c.
    @Test(arguments: [(0, true, 0), (1, true, 0), (1, false, 0), (3, true, 4), (3, false, 4), (4, true, 4), (4, false, 4), (5, true, 5)])
    func aDraggedSessionGoesBetweenOthersNotInsideOne(_ row: Int, above: Bool, gap: Int) {
        let r: [Row] = [.session(a), .chat(a), .session(b), .chat(b), .session(c)]
        #expect(SidebarListController.gap(proposed: row, above: above, in: r, nested: [b]) == gap)
    }

    @Test func aMapsPartIsFlushWithTheEdgesItsAt() {
        let map = CGRect(origin: .zero, size: DeskMap.placeSize)
        let left = DeskMap.frame(of: CGRect(x: 0.01, y: 0.02, width: 0.48, height: 0.96), in: map)
        #expect(left.minX == 0 && left.minY == 0 && left.height == map.height && left.width < map.width / 2 + 0.5)
        let sliver = DeskMap.frame(of: CGRect(x: 0.94, y: 0.5, width: 0.05, height: 0.49), in: map)
        #expect(sliver.width >= 5 && sliver.maxX == map.width && sliver.maxY == map.height, "never too thin to see")
    }

    @Test func aChatsAppsArentPickedAndBelongToIt() {
        for row in [Row.chat(a), .files(a), .moreCanvases(a, hidden: 2)] { #expect(row.isApp && !row.isHeading && row.sessionID == a) }
        #expect(Row.account(.mac).isHeading && Row.account(.mac).sessionID == nil)
    }

    @Test(arguments: [(ContainerPhase.running, "Sandbox · Running"), (.rebuilding, "Sandbox · Rebuilding"),
                      (.failed("x"), "Sandbox · Failed"), (.absent, "Sandbox · Not created yet")])
    func aSandboxHeadingSaysItsState(_ phase: ContainerPhase, line: String) {
        let section = SidebarSection(place: .sandbox, account: AccountTitle(name: "you"), state: SidebarSection.state(phase))
        #expect(section.placeLine == line)
        #expect(section.shortPlaceLine == (phase == .running ? "Sandbox" : line), "running goes without saying")
        #expect(SidebarSection(place: .mac, account: AccountTitle(name: "you"), state: nil).placeLine == "This Mac")
    }
}

/// The account line under the folder: who, then where as a chip.
@MainActor
struct SidebarAccountHeaderTests {
    private let palette = SidebarPalette(background: .black, foreground: .white, isDark: true)

    private func header(_ section: SidebarSection, width: CGFloat) -> SidebarAccountHeader {
        let header = SidebarAccountHeader()
        header.show(section, tip: nil, palette: palette)
        header.frame = NSRect(x: 0, y: 0, width: width, height: 26)
        header.layoutSubtreeIfNeeded()
        return header
    }

    @Test func theChipSaysWhereWhileThereIsRoom() {
        let you = AccountTitle(name: "you@example.com")
        #expect(header(SidebarSection(place: .sandbox, account: you, state: .running), width: 280).debugChipWord == "Sandbox")
        #expect(header(SidebarSection(place: .sandbox, account: you, state: .stopped), width: 280).debugChipWord == "Sandbox · Stopped")
        #expect(header(SidebarSection(place: .mac, account: you, state: nil), width: 280).debugChipWord == "This Mac")
        #expect(header(SidebarSection(place: .sandbox, account: you, state: .running), width: 120).debugChipWord == nil,
                "narrow: only its icon")
    }

    /// Amber on a brown sidebar couldn't be read: there it's the sidebar's own ink.
    @Test("The chip reads on every sidebar color", arguments: SidebarTheme.all.map(\.deep) + ["7A3F12", "E0442B", "1E4FD8", "FFFFFF", "000000"], [true, false])
    func theChipReads(_ hex: String, dark: Bool) throws {
        let palette = SidebarPalette(DeskColors(sidebarHex: hex, dark: dark))
        for place in [AgentPlace.mac, .sandbox] {
            let header = SidebarAccountHeader()
            header.show(SidebarSection(place: place, account: AccountTitle(name: "you"), state: place.isMac ? nil : .running),
                        tip: nil, palette: palette)
            let (ink, fill) = header.debugChipColors
            try #require(NSAppearance(named: palette.isDark ? .darkAqua : .aqua)).performAsCurrentDrawingAppearance {
                let under = palette.background.mixed(with: fill.withAlphaComponent(1), fill.alphaComponent)
                #expect(ink.contrast(with: under) >= 4.4, "\(place) on \(hex)")
            }
        }
    }

    @Test func anAccountNoChatHasNamedIsDimmed() {
        let unknown = AccountTitle(name: "Claude · sbx’s sign-in", isKnown: false)
        #expect(header(SidebarSection(place: .sandbox, account: unknown, state: .running), width: 280).debugNameColor == palette.muted)
        #expect(header(SidebarSection(place: .sandbox, account: AccountTitle(name: "you@example.com"), state: .running), width: 280)
            .debugNameColor == palette.foreground)
    }
}

/// The top band's two toggles, and the folder's menu.
@MainActor
struct SidebarHeaderControlsTests {
    @Test func folderSettingsHasAToggleAndAMenuItem() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "sidebar-header-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = WorkspaceController(workspace: Workspace(rootURL: root, containerName: "sidebar-header"),
                                             store: try WorkspaceStore.shared(root: root))
        let sidebar = SidebarListController(controller: controller)
        sidebar.view.frame = NSRect(x: 0, y: 0, width: 260, height: 600)
        sidebar.view.layoutSubtreeIfNeeded()
        var pressed: [String] = []
        sidebar.onToggleInspector = { pressed.append("inspector") }
        sidebar.onToggleSidebar = { pressed.append("sidebar") }
        let inspector = sidebar.debugInspectorToggle
        #expect(inspector.accessibilityPerformPress() && pressed == ["inspector"])
        #expect(inspector.accessibilityLabel() == "Show Folder Settings")
        sidebar.inspectorShown = true
        #expect(inspector.accessibilityLabel() == "Hide Folder Settings")
        #expect(inspector.frame.maxX <= sidebar.view.bounds.maxX && inspector.frame.minX > PaneStripView.trafficLightsWidth)
        let menu = sidebar.debugWorkspaceMenu()
        #expect(menu.items.count > 1 && menu.items[1].title == "Folder Settings…" && menu.items[1].action != nil)
    }

    /// With tabs the two toggles are in the tabs' row, and the folder's name
    /// moves up into their place.
    @Test func underTheTabsTheSidebarStartsWithItsFolder() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "sidebar-tabs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = WorkspaceController(workspace: Workspace(rootURL: root, containerName: "sidebar-tabs"),
                                             store: try WorkspaceStore.shared(root: root))
        let sidebar = SidebarListController(controller: controller)
        sidebar.isUnderTabRow = true   // (before its view is there, as when a window opens as a tab)
        sidebar.view.frame = NSRect(x: 0, y: 0, width: 260, height: 600)
        sidebar.view.layoutSubtreeIfNeeded()
        func top() -> CGFloat {
            sidebar.view.layoutSubtreeIfNeeded()
            let frame = sidebar.debugFolderHeader.frame
            return sidebar.view.isFlipped ? frame.minY : sidebar.view.bounds.height - frame.maxY
        }
        #expect(sidebar.debugInspectorToggle.isHidden && top() == 12)
        sidebar.isUnderTabRow = false
        #expect(!sidebar.debugInspectorToggle.isHidden && top() == 42)
    }
}

/// The accounts' tiles (`AccountRail`).
@MainActor
struct AccountRailTests {
    @Test(arguments: [("you@home.example", "Y"), ("  (work)", "W"), ("7up", "7"), ("—", "?"), ("", "?")])
    func aTileHasItsAccountsLetter(_ name: String, letter: String) {
        #expect(AccountRail.Tile(place: .mac, title: name, placeLine: "This Mac").letter == letter)
    }
}

/// The desk's colors (`DeskColors`), from a folder's sidebar color.
struct DeskColorsTests {
    private func contrast(_ a: NSColor, _ b: NSColor) -> CGFloat {
        func luminance(_ c: NSColor) -> CGFloat {
            guard let c = c.usingColorSpace(.sRGB) else { return 0 }
            func f(_ v: CGFloat) -> CGFloat { v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
            return 0.2126 * f(c.redComponent) + 0.7152 * f(c.greenComponent) + 0.0722 * f(c.blueComponent)
        }
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    @Test("Text reads on every sidebar color, dark and light", arguments: ["2A2320", "2B3550", "E0442B", "0F9D58", "FFD400", "808080", "FFFFFF", "000000"],
          [true, false])
    func textReads(_ hex: String, dark: Bool) {
        let d = DeskColors(sidebarHex: hex, dark: dark)
        #expect(contrast(d.ink, d.side) >= 7 && contrast(d.ink, d.rail) >= 7)
        #expect(contrast(d.dim, d.side) >= 4.5)
        #expect(contrast(d.workInk, d.workBar) >= 4.5 && contrast(d.barInk, d.workBar) >= 7)
    }

    @Test("A theme's sidebar is its own color, and text reads on it", arguments: SidebarTheme.all, [true, false])
    func themes(_ theme: SidebarTheme, dark: Bool) {
        let d = DeskColors(sidebarHex: theme.deep, dark: dark)
        #expect(contrast(d.ink, d.side) >= 7 && contrast(d.ink, d.rail) >= 7 && contrast(d.dim, d.side) >= 4.5)
        let picked = NSColor.hex(theme.deep).hslComponents, side = d.side.hslComponents
        if dark, picked.saturation > 0.42 { #expect(abs(side.saturation - picked.saturation) < 0.02, "\(theme.name) isn't greyed") }
    }

    @Test("A dark sidebar in a light window: the sidebar's a dark window's, the cards' a light one's",
          arguments: ["2B3550", "E0442B", "FFD400", "808080", "FFFFFF"])
    func darkSidebarInLight(_ hex: String) {
        let d = DeskColors.light(sidebarHex: hex, darkSidebar: true)
        let dark = DeskColors(sidebarHex: hex, dark: true), light = DeskColors(sidebarHex: hex, dark: false)
        #expect(d.sidebarIsDark && !d.isDark)
        #expect(d.side == dark.side && d.rail == dark.rail && d.ink == dark.ink && d.selected == dark.selected)
        #expect(contrast(d.ink, d.side) >= 7 && contrast(d.dim, d.side) >= 4.5)
        // The desk ends light, and an app's bar is the light one, its text still read on it.
        #expect(d.color(at: 2000) == light.end && d.workBar == light.workBar && d.edge == light.edge)
        #expect(contrast(d.barInk, d.workBar) >= 7)
        #expect(SidebarPalette(d).isDark)
        #expect(DeskColors.light(sidebarHex: hex, darkSidebar: false) == light)
    }

    @Test func cosmicIsOrange() {
        let side = DeskColors(sidebarHex: SidebarTheme.cosmic.deep, dark: true).side
        #expect(side.hslComponents.saturation > 0.95 && side.hslComponents.lightness > 0.24)
        // A muted pick stays the quiet background it was.
        #expect(DeskColors(sidebarHex: "2B3550", dark: true).side.hslComponents.saturation < 0.31)
    }

    @Test func theColorFadesOutAcrossTheDesk() {
        let d = DeskColors(sidebarHex: "2B3550", dark: true)
        #expect(d.color(at: 0) == d.side && d.color(at: 2000) == d.end)
        let shares = [0, 150, 314, 600, 834].map { d.color(at: $0).hslComponents.saturation }
        #expect(shares == shares.sorted(by: >), "less and less of it")
    }

    @Test("In full screen a dark desk is pure black by its edge; a light one's as it is",
          arguments: [("2B3550", true), ("E0442B", true), ("2B3550", false)])
    func fullScreen(_ hex: String, dark: Bool) {
        let d = DeskColors(sidebarHex: hex, dark: dark), full = d.inFullScreen
        #expect(full.side == d.side && full.color(at: 0) == d.side)
        #expect(full.fadesToBlack == dark && (full == d) == !dark)
        let end = full.color(at: 2000).usingColorSpace(.sRGB)
        #expect((end.map { max($0.redComponent, $0.greenComponent, $0.blueComponent) } == 0) == dark)
        #expect(DeskColors.tabRow(dark: dark, fullScreen: true) == (dark ? .hex("000000") : DeskColors.tabRow(dark: false)))
    }

    @Test("The fade is as wide everywhere, but black before a narrow screen's edge", arguments: [
        (1400, false, 834), (500, false, 834), (1400, true, 834), (500, true, 488), (0, true, 1),
    ] as [(CGFloat, Bool, CGFloat)])
    func fadeWidth(desk: CGFloat, toBlack: Bool, expected: CGFloat) {
        #expect(DeskGround.fadeWidth(desk: desk, toBlack: toBlack) == expected)
    }

    @Test(arguments: ["2B3550", "C96F52", "808080"])
    func hslComesBackTheSame(_ hex: String) {
        let color = NSColor.hex(hex), (h, s, l) = color.hslComponents
        let back = NSColor.hsl(h, s, l)
        #expect(abs(back.redComponent - color.redComponent) < 0.01 && abs(back.greenComponent - color.greenComponent) < 0.01
                && abs(back.blueComponent - color.blueComponent) < 0.01)
    }
}

/// The list itself, over a real workspace: a session's name, its Chat and its
/// apps, folding, and which row is filled.
@MainActor
final class SidebarFoldingTests {
    private typealias Row = SidebarListController.Row
    private let root = URL.temporaryDirectory.appending(path: "sidebar-folding-\(UUID().uuidString)", directoryHint: .isDirectory)
    private let controller: WorkspaceController
    private let sidebar: SidebarListController
    private let window: NSWindow
    private let chat: Session, fork: Session, idle: Session

    init() throws {
        let root = root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var config = WorkspaceConfig(policy: MountPolicy(), configured: true)
        config.runner = .mac
        try config.save(root: root)
        let names = ["Improve sidebar chat selector", "Try it in blue", "Fix the login test"]
        var sessions = names.enumerated().map { order, name in
            var session = Session(folderID: UUID(), agent: .claude, name: name, order: order, workdir: root.path, createdAt: .now)
            session.isChat = true
            session.isNamedByUser = true
            session.lastActiveAt = .now - Double(order + 1) * 240
            return session
        }
        sessions[1].forkedFrom = sessions[0].id
        (chat, fork, idle) = (sessions[0], sessions[1], sessions[2])
        let store = try WorkspaceStore.shared(root: root)
        controller = WorkspaceController(workspace: Workspace(rootURL: root, containerName: "sidebar-folding"), store: store)
        sidebar = SidebarListController(controller: controller)
        var state = store.state
        state.sessions = sessions
        store.setState(state, by: sidebar)
        window = NSWindow(contentRect: NSRect(x: -6000, y: 0, width: 300, height: 700), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = sidebar.view
        window.setContentSize(NSSize(width: 300, height: 700))
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    private func done() {
        controller.windowClosed()
        window.close()
    }

    private func board(_ name: String, for id: UUID) throws {
        let folder = CanvasBoard.boardsFolder(root: root).appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let page = #"{"id":"home","title":"Home","designs":[{"id":"a","title":"A","file":"a.html","width":390,"height":844}]}"#
        try Data("<p>A</p>".utf8).write(to: folder.appending(path: "a.html"))
        try Data(#"{"title":"\#(name)","pages":[\#(page)]}"#.utf8).write(to: folder.appending(path: CanvasBoard.fileName))
        #expect(controller.adoptBoard(folder, for: id))
    }

    /// The list reloads once the event under way is over.
    private func eventually(_ what: Comment, _ done: () -> Bool) async throws {
        for _ in 0..<150 where !done() { try await Task.sleep(for: .milliseconds(20)) }
        #expect(done(), what)
    }

    private func has(_ row: Row) -> Bool { sidebar.rows.contains { $0.id == row.id } }

    @Test func aSessionsBadgeHasTheColorAndIconPicked() async throws {
        defer { done() }
        try board("one", for: chat.id)
        let given = try #require(controller.session(id: chat.id)?.badgeTint)
        try await eventually("with a canvas: a color, and still its agent's logo") {
            let badge = sidebar.debugCell(chat.id)?.debugBadge
            return badge?.debugColor == given.color.cgColor && badge?.debugText == nil
        }
        controller.setLook(idle.id, color: .orange, icon: .text("L"))
        try await eventually("any session can have one") {
            let badge = sidebar.debugCell(idle.id)?.debugBadge
            return badge?.debugColor == DesignColor.orange.color.cgColor && badge?.debugText == "L"
        }
        let cell = try #require(sidebar.debugCell(idle.id))
        cell.layoutSubtreeIfNeeded()
        #expect(cell.debugLookButton.frame == cell.badgeRect && cell.badgeRect.width == SidebarMetrics.badgeSide)
        cell.debugShowPencil()
        cell.layoutSubtreeIfNeeded()
        #expect(cell.debugLookButton.image != nil && cell.debugLookButton.frame == cell.badgeRect, "the pencil's shade is right over it")
        controller.setLook(idle.id, color: nil, icon: nil)
        try await eventually("and give it back") {
            sidebar.debugCell(idle.id)?.debugBadge.debugColor == AgentKind.claude.badgeColor.cgColor
        }
    }

    @Test func aNameFoldsOverItsChatAndOnlyThePersonFoldsIt() async throws {
        defer { done() }
        #expect(sidebar.rows.allSatisfy { if case .session = $0 { true } else { false } }, "never opened, nothing beside them: names")
        controller.selection = .session(chat.id)
        try await eventually("opened: its chat and Files are under it") { has(.chat(chat.id)) && has(.files(chat.id)) }
        #expect(sidebar.debugAppRowView(.chat(chat.id))?.currentFill == sidebar.debugPalette.selectedFill, "you're in the chat")
        #expect(sidebar.debugRowView(chat.id)?.currentFill == nil, "one row is filled")

        controller.selection = .session(idle.id)
        try await eventually("another one opens") { has(.chat(idle.id)) }
        #expect(has(.chat(chat.id)), "the first stays unfolded")
        #expect(sidebar.debugAppCell(.chat(idle.id))?.debugIsBold == true)
        #expect(sidebar.debugAppCell(.chat(chat.id))?.debugIsBold == false, "not on the desk any more")

        sidebar.setFolded(true, of: idle.id)
        try await eventually("folded") { !has(.chat(idle.id)) && !has(.files(idle.id)) }
        #expect(sidebar.debugRowView(idle.id)?.currentFill == sidebar.debugPalette.selectedFill, "its name is where you are")
        #expect(controller.session(id: idle.id)?.isFolded == true, "kept")
        controller.selection = .session(chat.id)
        controller.selection = .session(idle.id)
        try await Task.sleep(for: .milliseconds(100))
        #expect(!has(.chat(idle.id)), "going to it doesn't unfold it")
        sidebar.setFolded(false, of: idle.id)
        try await eventually("unfolded") { has(.chat(idle.id)) }
    }

    @Test func aChangedCanvasHasADotUntilYouGoToIt() async throws {
        defer { done() }
        controller.selection = .session(chat.id)
        try board("One", for: chat.id)
        func canvas() -> Row? { sidebar.rows.first { if case .canvas = $0 { true } else { false } } }
        try await eventually("the canvas is under its chat") { canvas() != nil }
        // (Written a moment ago, it's still being drawn: a spinner first.)
        try await eventually("changed since the window opened: a dot") {
            controller.debugTickDrawing(at: .now + 5)
            return canvas().flatMap { sidebar.debugAppCell($0.id)?.app.mark } == .new
        }
        let row = try #require(canvas())
        #expect(sidebar.debugAppRowView(row.id)?.railHasMark == true, "the line stops short of it")
        #expect(sidebar.debugAppCell(row.id)?.app.note.isEmpty == false, "and says when")
        window.layoutIfNeeded()
        #expect(sidebar.debugAppCell(row.id)?.debugMarkX == SidebarMetrics.railX + 0.5, "on the line")
        sidebar.setFolded(true, of: chat.id)
        try await eventually("folded, the name has the dot") {
            controller.debugTickDrawing(at: .now + 5)
            return sidebar.debugCell(chat.id)?.fold.mark == .new
        }
    }
}
