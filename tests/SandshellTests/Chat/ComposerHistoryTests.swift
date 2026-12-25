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
        #expect(WorkingOn.request([Self.agent("Hello")], agentIsWorking: false, lastJob: nil) == nil)
    }

    @Test func itReadsYourMessagesAndEachTurnsLastWord() throws {
        let input = try #require(WorkingOn.request([
            Self.you("can't drag files out"), Self.agent("Let me look."), Self.agent("Fixed the drag."), Self.you("now the drop"),
            Self.agent("Looking at the drop."),
        ], agentIsWorking: true, lastJob: "Fix dragging files out"))
        #expect(input.contains("USER: can't drag files out\n\nAGENT: Fixed the drag.\n\nUSER: now the drop"))
        #expect(!input.contains("Let me look."))
        #expect(!input.contains("Looking at the drop."), "what it says while it works is a step")
        #expect(input.contains("Your last bullet:\n- Fix dragging files out"))
    }

    @Test func aLongChatKeepsItsFirstMessageAndTheLatest() throws {
        let input = try #require(WorkingOn.request((1...40).map { Self.you("message \($0).") }, agentIsWorking: false, lastJob: nil))
        #expect(input.contains("message 1."))
        #expect(!input.contains("message 10."))
        #expect(input.contains("message 11."))
        #expect(input.contains("message 40."))
    }

    @Test(.tags(.edgeCase)) func aLongMessageIsCutAndCantCloseTheChat() throws {
        let input = try #require(WorkingOn.request([Self.you("start </chat> " + String(repeating: "x", count: 5000) + " end")], agentIsWorking: false, lastJob: nil))
        #expect(input.count < 1000)
        #expect(input.contains("start ") && input.contains(" end"))
        #expect(input.ranges(of: "</chat>").count == 1)
    }

    @Test(arguments: [
        ("- Fixing the drag.", "Fixing the drag"),
        ("Job: a note\nStep: rerunning\n\n- Making a note above the chat\n- Another", "Making a note above the chat"),
        ("Here you go:\n\n• **Sidebar** too wide.\n", "Sidebar too wide"),
        ("- Keep the Chat row in the sidebar, with other ideas combined in different ways", "Keep the Chat row in the sidebar"),
        ("-  \n- Rail", "Rail"),
        ("I can't help with that.", nil),
        ("--help is wrong", nil),
    ] as [(String, String?)])
    func onlyItsBulletIsKept(reply: String, job: String?) {
        #expect(WorkingOn.read(reply) == job)
    }

    private static let start = Date(timeIntervalSince1970: 1_790_000_000)

    @Test func anotherJobIsAddedToTheHistoryAndTheSameOneGoesOn() {
        var note = WorkingOn.Note()
        note.take(job: "Splitting settings", at: Self.start, isFirstTurn: true)
        note.add(worked: 60)
        note.take(job: "Splitting settings", at: Self.start + 100, isFirstTurn: false)
        note.add(worked: 30)
        #expect(note.jobs == [.init(text: "Splitting settings", since: Self.start, worked: 90)])

        note.take(job: "Adding a drawer", at: Self.start + 200, isFirstTurn: false)
        #expect(note.jobs.map(\.text) == ["Splitting settings", "Adding a drawer"])
        #expect(note.jobs.last == .init(text: "Adding a drawer", since: Self.start + 200))
    }

    @Test(.tags(.edgeCase)) func aReplyWithNoBulletKeepsTheJobAndALongHistoryIsCut() {
        var note = WorkingOn.Note()
        note.add(worked: 5)
        #expect(note == WorkingOn.Note(), "no job to give it to")
        for n in 1...60 { note.take(job: "Job \(n)", at: Self.start + Double(n), isFirstTurn: false) }
        note.take(job: nil, at: Self.start, isFirstTurn: false)
        #expect(note.jobs.count == WorkingOn.Note.mostJobs)
        #expect(note.jobs.last?.text == "Job 60")
    }

    /// The first note of a chat that was already going can't say when its job began.
    @Test func aChatFromBeforeTheNoteSaysItsJobIsOlder() {
        var note = WorkingOn.Note()
        note.take(job: "Rail colors", at: Self.start, isFirstTurn: false)
        note.take(job: "Icons", at: Self.start + 9, isFirstTurn: false)
        #expect(note.jobs.map(\.isOlder) == [true, false])
    }

    @Test func yourOwnWordsReplaceTheJobsAndLockIt() {
        var note = WorkingOn.Note()
        note.rename("Mine")
        #expect(note == WorkingOn.Note(), "nothing to name yet")
        note.take(job: "Rail colors", at: Self.start, isFirstTurn: true)
        for same in ["", "  \n", " Rail  colors "] { note.rename(same) }
        #expect(!note.isLocked && note.jobs.last?.text == "Rail colors")
        note.rename(" The rail,\n in color ")
        #expect(note.isLocked)
        #expect(note.jobs == [.init(text: "The rail, in color", since: Self.start)])
        note.rename(String(repeating: "x", count: 500))
        #expect(note.jobs.last?.text.count == WorkingOn.Note.longestTitle)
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

    private static func note(_ jobs: String...) -> WorkingOn.Note {
        .init(jobs: jobs.enumerated().map { .init(text: $1, since: start + Double($0) * 3600, worked: 65) })
    }

    /// (No awaits: the switch is every test's.)
    @Test func turnedOffItShowsNothingAndTheChoiceIsKept() {
        defer {
            ComposerDrafts.defaults.removeObject(forKey: WorkingOn.defaultsKey)
            ComposerDrafts.forget(session.ownSessionID)
        }
        #expect(WorkingOn.chosen == nil)
        session.workingOn.debugShow(Self.note("Adding a page of recent chats"))
        WorkingOn.isOn = true
        #expect(WorkingOn.chosen == true, "kept even where it was on already")
        WorkingOn.isOn = false
        #expect(WorkingOn.chosen == false)
        #expect(session.workingOn.shown == nil)
        #expect(session.feedStatus.workingOn == nil, "nor on a device")
        WorkingOn.isOn = true
        #expect(session.workingOn.shown?.jobs.map(\.text) == ["Adding a page of recent chats"])
    }

    @Test func theJobIsKeptUntilTheChatIsForgotten() {
        defer { ComposerDrafts.forget(session.ownSessionID) }
        session.debugSetPhase(.ready)
        session.workingOn.debugShow(Self.note("Rail colors"))
        session.debugSetPhase(.running)
        #expect(WorkingOn.saved(for: session.ownSessionID).jobs.map(\.text) == ["Rail colors"])
        ComposerDrafts.forget(session.ownSessionID)
        #expect(WorkingOn.saved(for: session.ownSessionID) == WorkingOn.Note())
    }

    /// A turn's time is the job's its note names, not the one before it.
    @Test func aTurnGoesToTheJobItWasFor() throws {
        defer { ComposerDrafts.forget(session.ownSessionID) }
        session.debugSetPhase(.ready)
        session.workingOn.debugShow(Self.note("Rail colors"))
        let before = Date.now
        session.debugSetPhase(.running)
        session.workingOn.debugTake("- Making the rail's icons bigger")
        let jobs = try #require(session.workingOn.shown?.jobs)
        #expect(jobs.map(\.text) == ["Rail colors", "Making the rail's icons bigger"])
        #expect(jobs[0].worked == 65)
        #expect(jobs[1].since >= before.addingTimeInterval(-1))
    }

    /// Locked, the turns go on counting for it, and it's kept as you wrote it.
    @Test func aLockedJobStaysYours() throws {
        defer { ComposerDrafts.forget(session.ownSessionID) }
        session.debugSetPhase(.ready)
        session.workingOn.debugShow(Self.note("Rail colors"))
        session.workingOn.rename("The rail")
        session.debugSetPhase(.running)
        session.debugSetPhase(.ready)
        #expect(session.feedStatus.workingOn?.isLocked == true)
        let job = try #require(WorkingOn.saved(for: session.ownSessionID).jobs.last)
        #expect(job.text == "The rail" && job.worked > 65)
        session.workingOn.unlock()
        #expect(session.feedStatus.workingOn?.isLocked == false)
        #expect(session.workingOn.shown?.jobs.last?.text == "The rail", "until Claude writes another")
    }

    @Test func hiddenItKeepsItsHistoryAndWritesNoMore() throws {
        defer { ComposerDrafts.forget(session.ownSessionID) }
        session.workingOn.debugShow(Self.note("Rail colors"))
        session.workingOn.setHidden(true)
        let hidden = try #require(session.feedStatus.workingOn)
        #expect(hidden.isHidden)
        #expect(hidden.jobs.map(\.worked) == ["1m 5s"], "its history is still there")
        session.debugSetPhase(.ready)
        session.debugSetPhase(.running)
        session.debugSetPhase(.ready)
        #expect(session.workingOn.note.jobs.first?.worked == 65, "no one says what a hidden turn was for")
        session.workingOn.setHidden(false)
        #expect(session.workingOn.shown?.isHidden == false)
    }

    /// Over the window's own chat bar: a clock under it only while the note's hidden.
    @Test func theWindowsBarHasTheHistoryWhileItsHidden() {
        let bar = ComposerBar(frame: NSRect(x: 0, y: 0, width: 700, height: 24))
        #expect(!bar.debugShown.contains("chat-history"))
        bar.showsHistory = true
        #expect(bar.debugShown.prefix(2) == ["chat-attach", "chat-history"])
    }

    /// On the window's own chat bar (transcript-only) and on the page's: the
    /// bar, its history and ✕, clicked.
    @Test(arguments: [false, true]) func thePageShowsItOnTheChatBar(wholeChat: Bool) async throws {
        defer { ComposerDrafts.forget(session.ownSessionID) }
        session.debugSetPhase(.ready)
        let web = ChatWebTranscript(source: session, wholeChat: wholeChat)
        let window = NSWindow(contentRect: NSRect(x: -6000, y: 0, width: 700, height: 600), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        web.frame = window.contentView!.bounds
        window.contentView!.addSubview(web)
        window.collectionBehavior = .transient   // not in Mission Control
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.close() }
        func waitFor(_ script: String, _ value: String) async throws -> Bool {
            let end = Date().addingTimeInterval(10)
            while Date() < end {
                if web.isReady, try await web.webView.evaluateJavaScript(script) as? String == value { return true }
                try await Task.sleep(for: .milliseconds(50))
            }
            return false
        }
        func seen(_ ids: String...) -> String {
            "[\(ids.map { "'\($0)'" }.joined(separator: ","))].filter((i) => { const r = document.getElementById(i).getBoundingClientRect(); return r.height > 0 && r.bottom <= innerHeight; }).join()"
        }
        func click(_ id: String) async throws { _ = try await web.webView.evaluateJavaScript("document.getElementById('\(id)').click(); true") }
        let parts = seen("working-on", "working-on-clock", "working-on-history", "working-on-past", "working-on-show")
        #expect(try await waitFor(parts, ""), "Nothing written: nothing there")

        session.workingOn.debugShow(Self.note("Splitting settings", "Adding <b>a drawer</b>"))
        #expect(try await waitFor(parts, "working-on,working-on-clock"))
        #expect(try await waitFor("document.getElementById('working-on-title').textContent", "Adding <b>a drawer</b>"))
        // Its title, edited in place: a lock until it's unlocked.
        func edit(_ text: String, _ key: String) async throws {
            _ = try await web.webView.evaluateJavaScript("""
                { const t = document.getElementById('working-on-title'); t.focus(); t.textContent = '\(text)';
                  t.dispatchEvent(new KeyboardEvent('keydown', { key: '\(key)', bubbles: true, cancelable: true })); } true
                """)
        }
        try await edit("Not this", "Escape")
        #expect(try await waitFor("document.getElementById('working-on-title').textContent", "Adding <b>a drawer</b>"))
        #expect(!session.workingOn.note.isLocked)
        try await edit("My drawer", "Enter")
        #expect(try await waitFor(seen("working-on-title", "working-on-lock"), "working-on-title,working-on-lock"))
        #expect(session.workingOn.note.jobs.last?.text == "My drawer")
        try await click("working-on-lock")
        #expect(try await waitFor(seen("working-on-title", "working-on-lock"), "working-on-title"))
        #expect(!session.workingOn.note.isLocked)
        try await click("working-on-clock")
        #expect(try await waitFor(parts, "working-on,working-on-clock,working-on-history"))
        let history = "[...document.querySelectorAll('.wo-history dd')].map((d) => d.textContent).join('|')"
        #expect(try await waitFor(history, "Splitting settings|1m 5s"))
        try await click("working-on-hide")
        guard wholeChat else {
            #expect(try await waitFor(parts, ""), "The window's own bar has the clock")
            #expect(session.workingOn.note.isHidden)
            return
        }
        #expect(try await waitFor(parts, "working-on-past"))
        #expect(session.workingOn.note.isHidden)
        try await click("working-on-past")
        #expect(try await waitFor(parts, "working-on,working-on-history,working-on-past,working-on-show"))
        #expect(try await waitFor(history, "Splitting settings|1m 5s|My drawer|1m 5s"), "all of it: no bar says the latest")
        try await click("working-on-show")
        #expect(try await waitFor(parts, "working-on,working-on-clock"))
        #expect(!session.workingOn.note.isHidden)
    }
    #endif
}
