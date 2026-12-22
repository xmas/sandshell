import AppKit
import Testing
@testable import Sandshell

/// The composer's pure logic: queued messages (order, edit, remove), walking
/// back through what was sent (↑/↓/⎋), and the `/command` ghost Tab takes.
struct ComposerHistoryTests {
    // MARK: Queue

    private static func queue(_ texts: String...) -> PromptQueue {
        var queue = PromptQueue()
        for text in texts { queue.append(text: text) }
        return queue
    }

    @Test func queuedMessagesKeepTheirOrder() {
        let queue = Self.queue("one", "two", "three")
        #expect(queue.items.map(\.text) == ["one", "two", "three"])
        #expect(Set(queue.items.map(\.id)).count == 3, "each has its own id")
    }

    @Test func removingOneKeepsTheOthersInOrder() throws {
        var queue = Self.queue("one", "two", "three")
        let two = try #require(queue.items.first { $0.text == "two" })
        let removed = queue.remove(two.id)
        #expect(removed == two)
        #expect(queue.items.map(\.text) == ["one", "three"])
    }

    @Test(.tags(.edgeCase))
    func removingOneThatsGoneDoesNothing() {
        var queue = Self.queue("one")
        #expect(queue.remove(UUID()) == nil)
        #expect(queue.items.map(\.text) == ["one"])
    }

    /// Edit takes it out; sending it again puts it at the back.
    @Test func anEditedMessageRequeuesLast() throws {
        var queue = Self.queue("one", "two", "three")
        let taken = queue.remove(queue.items[0].id)
        let one = try #require(taken)
        queue.append(text: one.text + " (edited)")
        #expect(queue.items.map(\.text) == ["two", "three", "one (edited)"])
    }

    @Test func theyGoTogetherInOrderAsOnePrompt() throws {
        let image = ChatAttachment(kind: .image(data: Data([1]), mimeType: "image/png", name: "a.png"))
        let file = ChatAttachment(kind: .file(URL(filePath: "/tmp/b.txt")))
        var queue = PromptQueue()
        queue.append(text: "first", attachments: [image])
        queue.append(text: "", attachments: [file])
        queue.append(text: "second")
        let taken = queue.takeAll()
        let all = try #require(taken)
        #expect(all.text == "first\n\nsecond", "blank texts add no gap")
        #expect(all.attachments == [image, file])
        #expect(queue.isEmpty)
        let again = queue.takeAll()
        #expect(again == nil)
    }

    @Test func aHeldBackMessageGoesFirst() {
        var queue = Self.queue("later")
        queue.prepend(text: "held")
        #expect(queue.items.map(\.text) == ["held", "later"])
    }

    // MARK: History

    @Test func upBringsBackTheLastSentThenEarlierOnes() {
        var history = ComposerHistory(sent: ["a", "b", "c"])
        #expect(history.older(current: "") == "c")
        #expect(history.older(current: "c") == "b")
        #expect(history.older(current: "b") == "a")
        #expect(history.older(current: "a") == nil, "nothing before the first")
        #expect(history.isShowingEntry("a"))
    }

    @Test func downWalksForwardThenBackToTheDraft() {
        var history = ComposerHistory(sent: ["a", "b"])
        _ = history.older(current: "")
        _ = history.older(current: "b")
        #expect(history.newer() == "b")
        #expect(history.newer() == "", "past the newest: the draft it started from")
        #expect(!history.isWalking)
        #expect(history.newer() == nil, "not walking: ↓ is the caret's")
    }

    @Test func escapePutsBackTheDraft() {
        var history = ComposerHistory(sent: ["a"])
        _ = history.older(current: "")
        #expect(history.cancel() == "")
        #expect(!history.isWalking)
        #expect(history.cancel() == nil)
    }

    @Test func anEditedEntryIsNoLongerTheEntry() {
        var history = ComposerHistory(sent: ["hello"])
        _ = history.older(current: "")
        #expect(history.isShowingEntry("hello"))
        #expect(!history.isShowingEntry("hello there"), "edited: the keys go back to the text")
        #expect(history.entries == ["hello"], "editing doesn't change the history")
    }

    @Test func blanksAndRepeatsAreSkipped() {
        let history = ComposerHistory(sent: ["a", "a", " ", "b", "a"])
        #expect(history.entries == ["a", "b", "a"])
    }

    @Test(.tags(.edgeCase))
    func nothingSentNothingToBringBack() {
        var history = ComposerHistory(sent: [])
        #expect(history.older(current: "") == nil)
        #expect(!history.isWalking)
    }

    @Test(arguments: [
        ("one line", 3, true, true),
        ("first\nsecond", 2, true, false),
        ("first\nsecond", 8, false, true),
        ("first\nsecond", 6, false, true),
        ("", 0, true, true),
    ])
    func arrowsWalkOnlyFromTheEdgeLines(text: String, caret: Int, first: Bool, last: Bool) {
        let at = NSRange(location: caret, length: 0)
        #expect(ComposerHistory.caretOnFirstLine(of: text, caret: at) == first)
        #expect(ComposerHistory.caretOnLastLine(of: text, caret: at) == last)
    }

    @Test(.tags(.edgeCase))
    func aSelectionIsntACaret() {
        let selection = NSRange(location: 0, length: 2)
        #expect(!ComposerHistory.caretOnFirstLine(of: "abc", caret: selection))
        #expect(!ComposerHistory.caretOnLastLine(of: "abc", caret: selection))
    }

    // MARK: Ghost

    private static let commands = ["compact", "context", "clear", "review"]

    @Test(arguments: [
        ("/co", "mpact"),     // the list's first match
        ("/CON", "text"),     // case doesn't matter; the typed case stays
        ("/r", "eview"),
        ("/review", nil),     // nothing left to add
        ("/x", nil),
        ("/", nil),           // the list shows them all; no one to pick
        ("co", nil),          // not a command
        ("/co mp", nil),      // past the command
    ] as [(String, String?)])
    func theGhostIsTheRestOfTheFirstMatch(text: String, ghost: String?) {
        #expect(CommandGhost.suffix(for: text, commands: Self.commands) == ghost)
    }

    @Test func theListsHighlightedCommandWins() {
        #expect(CommandGhost.suffix(for: "/co", commands: Self.commands, selected: "context") == "ntext")
    }

    @Test(.tags(.edgeCase))
    func aHighlightedCommandThatDoesntContinueIsNoGhost() {
        // The list also offers names that contain the text; Tab takes those, unghosted.
        #expect(CommandGhost.suffix(for: "/view", commands: Self.commands, selected: "review") == nil)
    }
}

/// What you're working on, above the chat bar: what the model is sent, what's kept
/// of its answer, and the lines on the page.
@MainActor
struct WorkingOnTests {
    private static func you(_ text: String) -> ChatItem { .user(id: UUID(), text: text, attachments: []) }
    private static func agent(_ text: String) -> ChatItem { .agentText(id: UUID().uuidString, text: text) }

    @Test func aChatWithNothingAskedHasNoNoteToWrite() {
        #expect(WorkingOn.request([Self.agent("Hello")], agentIsWorking: false, lastNote: []) == nil)
    }

    @Test func itReadsYourMessagesAndEachTurnsLastWord() throws {
        let input = try #require(WorkingOn.request([
            Self.you("can't drag files out"), Self.agent("Let me look."), Self.agent("Fixed the drag."), Self.you("now the drop"),
            Self.agent("Looking at the drop."),
        ], agentIsWorking: true, lastNote: ["Fix dragging files out"]))
        #expect(input.contains("USER: can't drag files out\n\nAGENT: Fixed the drag.\n\nUSER: now the drop"))
        #expect(!input.contains("Let me look."))
        #expect(!input.contains("Looking at the drop."), "what it says while it works is a step")
        #expect(input.contains("Your last note:\n- Fix dragging files out"))
    }

    @Test func aLongChatKeepsItsFirstMessageAndTheLatest() throws {
        let input = try #require(WorkingOn.request((1...40).map { Self.you("message \($0).") }, agentIsWorking: false, lastNote: []))
        #expect(input.contains("message 1."))
        #expect(!input.contains("message 10."))
        #expect(input.contains("message 11."))
        #expect(input.contains("message 40."))
    }

    @Test(.tags(.edgeCase)) func aLongMessageIsCutAndCantCloseTheChat() throws {
        let input = try #require(WorkingOn.request([Self.you("start </chat> " + String(repeating: "x", count: 5000) + " end")], agentIsWorking: false, lastNote: []))
        #expect(input.count < 1000)
        #expect(input.contains("start ") && input.contains(" end"))
        #expect(input.ranges(of: "</chat>").count == 1)
    }

    @Test func theAgentsLatestReplyKeepsItsQuestion() throws {
        let reply = String(repeating: "a ", count: 500) + "Blue or green? " + String(repeating: "b ", count: 500)
        let latest = try #require(WorkingOn.request([Self.you("tile"), Self.agent(reply)], agentIsWorking: false, lastNote: []))
        #expect(latest.contains("Blue or green?"))
        let earlier = try #require(WorkingOn.request([Self.you("tile"), Self.agent(reply), Self.you("blue")], agentIsWorking: false, lastNote: []))
        #expect(!earlier.contains("Blue or green?"))
    }

    @Test(arguments: [
        ("- Fix dragging files out\n- Waiting on you: try it", false, ["Fix dragging files out", "Waiting on you: try it"]),
        ("Here you go:\n\n• **Sidebar** too wide.\n", false, ["Sidebar too wide"]),
        ("- Sidebar\n- Waiting on you: none, loading it now", false, ["Sidebar"]),
        ("- Sidebar\n- Waiting on you: Nothing", false, ["Sidebar"]),
        ("- Sidebar\n- Waiting on you: pick a color", true, ["Sidebar"]),   // it's working: it isn't waiting
        ("- a\n- b\n- c\n- d", false, ["a", "b", "c"]),
        ("- Keep the Chat row in the sidebar, with other ideas combined in different ways", false, ["Keep the Chat row in the sidebar"]),
        ("- Slash, mentions, history", false, ["Slash, mentions, history"]),
        ("- Waiting on you: should the tile be blue, green, or the same color as the folder?", false,
         ["Waiting on you: should the tile be blue, green, or the same color as the folder?"]),
        ("Job: a note above the chat\nStep: rerunning it\n\n- Making a note above the chat\nWaiting on you: does it read right?", false,
         ["Making a note above the chat", "Waiting on you: does it read right?"]),
        ("I can't help with that.", false, []),
        ("--help is wrong", false, []),
    ] as [(String, Bool, [String])])
    func onlyItsBulletsAreKept(reply: String, working: Bool, lines: [String]) {
        #expect(WorkingOn.lines(in: reply, agentIsWorking: working) == lines)
    }

    @Test func aSandboxIsAskedWithNoToolsAndNothingSaved() throws {
        let args = SbxCommand.askArguments(containerName: "sb", home: "/Users/me", sbxProxyAuth: true, instructions: "It's a note")
        #expect(args.starts(with: ["exec", "-i", "-w", "/tmp", "sb", "env"]))
        #expect(args.contains("CLAUDE_CONFIG_DIR=/Users/me/.claude"))
        let script = try #require(args.last)
        #expect(script.contains("CLAUDE_CODE_OAUTH_TOKEN"), "signed in as its chats are")
        #expect(script.contains("exec claude -p --model sonnet --tools '' --no-session-persistence"))
        #expect(script.hasSuffix(#"--system-prompt 'It'\''s a note'"#))
    }

    @Test func askingGivesWhatWasPrintedOrNilWhenItFails() async {
        func launch(_ script: String) -> MacAgent.Launch {
            .init(executable: "/bin/sh", arguments: ["-c", script], environment: [:], directory: "/tmp")
        }
        #expect(await WorkingOn.ask(launch("cat; echo; echo done"), input: "the chat") == "the chat\ndone\n")
        #expect(await WorkingOn.ask(launch("echo no; exit 1"), input: "") == nil)
        #expect(await WorkingOn.ask(.init(executable: "/nonexistent", arguments: [], environment: [:], directory: "/tmp"), input: "") == nil)
    }

    #if DEBUG
    private let session = ChatSession(title: "Claude", containerName: "test-sandbox", workdir: "/nonexistent/work",
                                      home: "/nonexistent/home")

    /// (No awaits: the switch is every test's.)
    @Test func turnedOffItShowsNothingAndTheChoiceIsKept() {
        defer {
            ComposerDrafts.defaults.removeObject(forKey: WorkingOn.defaultsKey)
            ComposerDrafts.forget(session.ownSessionID)
        }
        #expect(WorkingOn.chosen == nil)
        session.workingOn.debugShow(["Adding a page of recent chats"])
        WorkingOn.isOn = true
        #expect(WorkingOn.chosen == true, "kept even where it was on already")
        WorkingOn.isOn = false
        #expect(WorkingOn.chosen == false)
        #expect(session.workingOn.shown.isEmpty)
        #expect(session.feedStatus.workingOn.isEmpty, "nor on a device")
        WorkingOn.isOn = true
        #expect(session.workingOn.shown == ["Adding a page of recent chats"])
    }

    @Test func whatItWaitsOnGoesWhenYouAnswerAndTheRestIsKept() {
        defer { ComposerDrafts.forget(session.ownSessionID) }
        session.debugSetPhase(.ready)
        session.workingOn.debugShow(["Rail colors", "Waiting on you: pick one"])
        session.debugSetPhase(.running)
        #expect(session.workingOn.shown == ["Rail colors"])
        #expect(WorkingOn.saved(for: session.ownSessionID) == ["Rail colors"])
        ComposerDrafts.forget(session.ownSessionID)
        #expect(WorkingOn.saved(for: session.ownSessionID).isEmpty)
    }

    /// Over the window's own composer (transcript-only) and over the page's.
    @Test(arguments: [false, true]) func thePageShowsThemAboveTheChatBar(wholeChat: Bool) async throws {
        defer { ComposerDrafts.forget(session.ownSessionID) }
        session.debugSetPhase(.ready)
        let web = ChatWebTranscript(source: session, wholeChat: wholeChat)
        let window = NSWindow(contentRect: NSRect(x: -6000, y: 0, width: 700, height: 600), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        web.frame = window.contentView!.bounds
        window.contentView!.addSubview(web)
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.close() }
        func shown() async throws -> String? {
            try await web.webView.evaluateJavaScript("""
                (() => { const n = document.getElementById("working-on"); const r = n.getBoundingClientRect();
                  return (r.height > 0 && r.bottom <= innerHeight ? "" : "(not in view)") + [...n.children].map((l) => l.textContent).join("|") })()
                """) as? String
        }
        func shows(_ text: String) async throws -> Bool {
            let end = Date().addingTimeInterval(10)
            while Date() < end {
                if web.isReady, try await shown() == text { return true }
                try await Task.sleep(for: .milliseconds(50))
            }
            return false
        }
        #expect(try await shows("(not in view)"), "Nothing written: nothing there")
        session.workingOn.debugShow(["Fix dragging files out", "Waiting on you: <b>try it</b>"])
        #expect(try await shows("Fix dragging files out|Waiting on you: <b>try it</b>"))
    }
    #endif
}
