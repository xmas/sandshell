import AppKit
import Testing
@testable import Sandshell

/// The composer: its readout (`$0.47 · 38%`), the choosers' titles, which
/// controls a chat shows, and the pill with its Send/Stop button.
@MainActor
struct ComposerBarTests {
    // MARK: Readout

    @Test func theReadoutIsContextThenCost() {
        let text = ClaudeReadout.text(cost: 0.47, percent: 38)
        #expect(text == "\(38.formatted(.percent)) context · \(ClaudeStatsFormat.usd(0.47))")
    }

    @Test func theReadoutShowsWhicheverHalfItHas() {
        #expect(ClaudeReadout.text(cost: nil, percent: 38) == "\(38.formatted(.percent)) context")
        #expect(ClaudeReadout.text(cost: 1.5, percent: nil) == ClaudeStatsFormat.usd(1.5))
        #expect(ClaudeReadout.text(cost: nil, percent: nil).isEmpty)
    }

    @Test(arguments: [
        (380, 1000, 38),
        (999, 1000, 99),     // rounded down, like the strip's
        (0, 200_000, 0),
        (250_000, 200_000, 125),
    ])
    func contextPercent(used: Int, size: Int, percent: Int) {
        #expect(ClaudeReadout.percent(used: used, size: size) == percent)
    }

    @Test(.tags(.edgeCase))
    func noContextWindowHasNoPercent() {
        #expect(ClaudeReadout.percent(used: 10, size: 0) == nil)
    }

    @Test func thePricedConversationBeatsThisRunsCost() {
        let convo = ClaudeUsageTotals(messages: 12, costUSD: 2.25)
        #expect(ClaudeReadout.cost(conversation: convo, run: 0.4) == 2.25)
    }

    @Test(arguments: [nil, ClaudeUsageTotals(messages: 0, costUSD: 0)])
    func withoutAPricedConversationItsThisRun(conversation: ClaudeUsageTotals?) {
        #expect(ClaudeReadout.cost(conversation: conversation, run: 0.4) == 0.4)
        #expect(ClaudeReadout.cost(conversation: conversation, run: nil) == nil)
    }

    // MARK: Chooser titles

    @Test func choosersNameTheirDefaults() {
        #expect(ClaudeReadout.modelTitle(nil) == "Default model")
        #expect(ClaudeReadout.modelTitle("") == "Default model")
        #expect(ClaudeReadout.effortTitle(nil) == "Default effort")
    }

    @Test func choosersNameTheirPicks() {
        #expect(ClaudeReadout.effortTitle("high") == "High")
        #expect(ClaudeReadout.modelTitle("claude-opus-5-5") == "Opus 5.5")
        #expect(ClaudeReadout.modelTitle("claude-opus-5-5[1m]") == "Opus 5.5", "Claude Code's 1M suffix is the same model")
    }

    // MARK: Which controls

    @Test func aClaudeChatHasItsChoosersAndADetailsReadoutFromTheStart() {
        let pieces = ComposerPieces.for(agent: .claude, hasModels: true, hasModes: true, hasExtras: true, hasUsage: false)
        #expect(pieces == ComposerPieces(claudeChoosers: true, agentModel: false, mode: true, mcp: true,
                                         readout: true, readoutOpensDetails: true))
    }

    @Test func otherAgentsUseTheirOwnModelsAndShowUsageOnlyOnceTheyHaveIt() {
        let before = ComposerPieces.for(agent: .codex, hasModels: true, hasModes: true, hasExtras: false, hasUsage: false)
        #expect(before == ComposerPieces(claudeChoosers: false, agentModel: true, mode: true, mcp: false,
                                         readout: false, readoutOpensDetails: false))
        let after = ComposerPieces.for(agent: .codex, hasModels: true, hasModes: true, hasExtras: false, hasUsage: true)
        #expect(after.readout && !after.readoutOpensDetails)
    }

    @Test func mcpShowsOnlyThroughTheAdapterWrapper() {
        #expect(!ComposerPieces.for(agent: .claude, hasModels: false, hasModes: false, hasExtras: false, hasUsage: true).mcp)
    }

    @Test func nothingToChooseHidesTheChooser() {
        let pieces = ComposerPieces.for(agent: .gemini, hasModels: false, hasModes: false, hasExtras: false, hasUsage: false)
        #expect(!pieces.agentModel && !pieces.mode && !pieces.readout)
    }

    // MARK: The pill

    @Test func thePillIsFortyEightPointsWithTheRoundButtonInside() throws {
        let composer = ChatComposerView(frame: NSRect(x: 0, y: 0, width: 600, height: 48))
        composer.layoutSubtreeIfNeeded()
        #expect(composer.fittingSize.height == ChatComposerView.minHeight)
        #expect(composer.layer?.cornerRadius == 24)
        #expect(composer.layer?.shadowOpacity == 0, "no drop shadow")
        let button = composer.sendButton.frame
        #expect(button.size == NSSize(width: 24, height: 24))
        #expect(composer.bounds.contains(button), "inside the pill")
        #expect(abs(button.midY - composer.bounds.midY) <= 0.5, "centred on one line")
        #expect(abs(composer.bounds.maxX - button.maxX - 13) <= 0.5, "14 pt in from the right, less the border")
    }

    /// The composer and its controls (and messages queued above it) never
    /// hold a pane wide: a chat goes down to 380 pt, the controls giving way
    /// in turn. In a wide pane the composer takes the readable width, queue
    /// or no queue.
    @Test(arguments: [(CGFloat(380), false), (300, true), (1200, false), (1200, true)])
    func aChatGoesNarrow(width: CGFloat, queued: Bool) {
        let session = ChatSession(title: "Claude", containerName: "test-sandbox", workdir: "/nonexistent/work",
                                  home: "/nonexistent/home")
        if queued {
            // Not started: it waits, as it would behind a turn.
            session.sendWhenReady(text: "A long queued message " + String(repeating: "that goes on ", count: 40), attachments: [])
        }
        let view = ChatSessionView(session: session)
        // Long unbreakable text in the transcript doesn't widen it.
        session.debugApply(["sessionUpdate": "user_message_chunk",
                            "content": ["type": "text", "text": "A question with a_very_long_unbreakable_identifier_in_it_that_goes_on_and_on"]])
        session.debugApply(["sessionUpdate": "agent_message_chunk", "messageId": "a",
                            "content": ["type": "text", "text": "An answer.\n\n```\nlet code = \"a long line of code that would like to be wide\"\n```"]])
        // Held to the width only as firmly as a split view holds its panes.
        let pane = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 600))
        view.translatesAutoresizingMaskIntoConstraints = false
        pane.addSubview(view)
        let held = view.widthAnchor.constraint(equalToConstant: width)
        held.priority = .init(250)
        NSLayoutConstraint.activate([
            held,
            view.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
            view.topAnchor.constraint(equalTo: pane.topAnchor),
            view.heightAnchor.constraint(equalToConstant: 600),
        ])
        pane.layoutSubtreeIfNeeded()
        #expect(view.frame.width == width, "nothing in it insists on more")
        let bar = view.debugBarFrame
        #expect(bar.minX >= 0 && bar.maxX <= width, "the controls stay inside (\(bar))")
        #expect(view.debugComposer.frame.maxX <= width)
        let composer = view.debugComposer.frame.width
        if width > ChatWebTranscript.readableWidth + 32 {
            #expect(composer == ChatWebTranscript.readableWidth, "the readable width, less its margins (\(composer))")
        }
        if queued {
            #expect(!view.debugQueuedView.isHidden)
            #expect(view.debugQueuedView.debugCards.allSatisfy { $0.frame.width == composer }, "cards as wide as the composer")
        }
    }

    /// A Claude chat's bar: `+`, the one chooser, the ring.
    private func claudeBar(width: CGFloat, failing: [String] = []) -> ComposerBar {
        let bar = ComposerBar(frame: NSRect(x: 0, y: 0, width: width, height: 24))
        bar.modePopup.set([.init(id: "default", title: "Ask"), .init(id: "auto", title: "Auto")], current: "auto")
        bar.showMCP(count: 3, failing: failing)
        bar.claude.showModel(title: "Opus 5.5", id: "claude-opus-5-5", color: .labelColor)
        bar.claude.showEffort(title: "Extra High", id: "xhigh", color: .secondaryLabelColor)
        bar.pieces = ComposerPieces(claudeChoosers: true, mode: true, mcp: true, readout: true, readoutOpensDetails: true)
        bar.readoutText = "38% context · $12.47"
        bar.contextFraction = 0.38
        bar.choicesChanged()
        bar.layoutSubtreeIfNeeded()
        return bar
    }

    /// Four controls, whatever the width: `+`, the approval mode, the model,
    /// the ring. A narrow pane shortens the model's; nothing leaves the bar.
    @Test(arguments: [(CGFloat(700), "Opus 5.5 · Extra High"), (240, "Opus 5.5")])
    func fourControlsAndTheChooserShortens(width: CGFloat, title: String) {
        let bar = claudeBar(width: width)
        #expect(bar.debugShown == ["chat-attach", "chat-mode", "chat-model", "chat-details"])
        #expect(bar.modeTitle == "Auto")
        #expect(bar.chooserTitle == title)
        #expect(bar.debugShownFrames.allSatisfy { $0.maxX <= width + 0.5 }, "\(bar.debugShownFrames)")
    }

    /// No room for the model either: it's in Session details, behind the ring, and back when there's room.
    @Test func withNoRoomTheChooserIsInTheRing() {
        let bar = claudeBar(width: 150)
        #expect(bar.debugShown == ["chat-attach", "chat-mode", "chat-details"])
        #expect(bar.debugShownFrames.allSatisfy { $0.maxX <= 150.5 }, "\(bar.debugShownFrames)")
        bar.setFrameSize(NSSize(width: 700, height: 24))
        bar.layoutSubtreeIfNeeded()
        #expect(bar.debugShown == ["chat-attach", "chat-mode", "chat-model", "chat-details"])
        #expect(bar.chooserTitle == "Opus 5.5 · Extra High")
    }

    @Test func aFailingMCPServerShowsOnTheBar() {
        #expect(claudeBar(width: 700, failing: ["github"]).debugShown == ["chat-attach", "chat-mcp", "chat-mode", "chat-model", "chat-details"])
    }

    /// Model and effort in one menu, the approval modes in their own, the current ones checked.
    @Test func theMenusHaveModelAndEffortAndTheModes() throws {
        let bar = claudeBar(width: 700)
        let menu = bar.chooserMenu()
        let headers = menu.items.filter(\.isSectionHeader).map(\.title)
        #expect(headers == ["Model", "Effort"])
        let checked = menu.items.filter { $0.state == .on }.map(\.title)
        #expect(bar.modeMenu().items.map(\.title) == ["Approvals", "Ask", "Auto"])
        #expect(bar.modeMenu().items.filter { $0.state == .on }.map(\.title) == ["Auto"])
        #expect(checked.contains("Extra High"), "the current effort (\(checked))")
    }

    @Test func pickingAnApprovalModeSetsIt() throws {
        let bar = claudeBar(width: 700)
        var picked: String?
        bar.modePopup.onPick = { picked = $0 }
        let ask = try #require(bar.modeMenu().items.first { $0.title == "Ask" })
        _ = ask.target?.perform(ask.action, with: ask)
        #expect(picked == "default")
    }

    @Test func anotherAgentHasItsModelAndMode() {
        let bar = ComposerBar(frame: NSRect(x: 0, y: 0, width: 700, height: 24))
        bar.modelPopup.set([.init(id: "gpt-5", title: "GPT-5")], current: "gpt-5")
        bar.modePopup.set([.init(id: "read-only", title: "Read Only")], current: "read-only")
        bar.pieces = ComposerPieces(agentModel: true, mode: true)
        bar.choicesChanged()
        #expect(bar.chooserTitle == "GPT-5")
        #expect(bar.modeTitle == "Read Only")
        #expect(bar.chooserMenu().items.filter(\.isSectionHeader).map(\.title) == ["Model"])
    }

    #if DEBUG
    // MARK: Keys in the composer

    private static let up = #selector(NSResponder.moveUp(_:))
    private static let down = #selector(NSResponder.moveDown(_:))
    private static let tab = #selector(NSResponder.insertTab(_:))
    private static let escape = #selector(NSResponder.cancelOperation(_:))

    @Test func upAndDownWalkWhatWasSent() {
        let composer = ChatComposerView(frame: NSRect(x: 0, y: 0, width: 600, height: 48))
        composer.sentHistory = { ["first", "second"] }
        composer.debugCommand(Self.up)
        #expect(composer.debugText == "second")
        composer.debugCommand(Self.up)
        #expect(composer.debugText == "first")
        composer.debugCommand(Self.down)
        #expect(composer.debugText == "second")
        composer.debugCommand(Self.down)
        #expect(composer.debugText.isEmpty, "past the newest: the empty draft again")
    }

    @Test func escapeLeavesTheHistory() {
        let composer = ChatComposerView(frame: NSRect(x: 0, y: 0, width: 600, height: 48))
        composer.sentHistory = { ["first"] }
        var escaped = false
        composer.onEscape = { escaped = true; return true }
        composer.debugCommand(Self.up)
        composer.debugCommand(Self.escape)
        #expect(composer.debugText.isEmpty)
        #expect(!escaped, "⎋ went to the history, not the chat (it would stop a turn)")
    }

    @Test func upInADraftIsTheCaretsNotTheHistorys() {
        let composer = ChatComposerView(frame: NSRect(x: 0, y: 0, width: 600, height: 48))
        composer.sentHistory = { ["first"] }
        composer.setDraft("my draft")
        composer.debugCommand(Self.up)
        #expect(composer.debugText == "my draft")
    }

    @Test func anEditedRecallStopsTheWalk() {
        let composer = ChatComposerView(frame: NSRect(x: 0, y: 0, width: 600, height: 48))
        composer.sentHistory = { ["first", "second"] }
        composer.debugCommand(Self.up)
        composer.debugType("second, edited")
        composer.debugCommand(Self.up)
        #expect(composer.debugText == "second, edited")
    }

    @Test func theSuggestionIsThePlaceholderAndTabTakesIt() {
        let composer = ChatComposerView(frame: NSRect(x: 0, y: 0, width: 600, height: 48))
        #expect(composer.debugPlaceholder.hasPrefix("Message Claude…"))
        composer.suggestion = "Run the tests"
        #expect(composer.debugPlaceholder == "Run the tests")
        composer.debugCommand(Self.tab)
        #expect(composer.debugText == "Run the tests")
        composer.suggestion = nil
        #expect(composer.debugPlaceholder.hasPrefix("Message Claude…"))
    }

    /// While the agent starts there's no pill (any box looks like somewhere to
    /// type); it takes its place, at the same height, once it's ready.
    @Test func whileTheAgentStartsThereIsNoPill() {
        let composer = ChatComposerView(frame: NSRect(x: 0, y: 0, width: 600, height: 48))
        composer.suggestion = "Run the tests"
        let height = composer.fittingSize.height
        composer.setEnabled(false)
        #expect(composer.isAway && !composer.isEnabled)
        #expect(composer.subviews.allSatisfy { $0.isHidden })
        composer.updateLayer()
        #expect(composer.layer?.backgroundColor == nil && composer.layer?.borderColor == NSColor.clear.cgColor)
        #expect(composer.fittingSize.height == height, "nothing moves when it appears")

        // What's put in it meanwhile (a link's prompt, a dropped file) waits out of sight.
        composer.setDraft("Fix the login")
        composer.addAttachments([ChatAttachment(kind: .file(URL(filePath: "/tmp/brief.txt")))])
        #expect(composer.subviews.allSatisfy { $0.isHidden })

        composer.setEnabled(true)
        #expect(!composer.isAway && composer.isEnabled)
        #expect(composer.subviews.allSatisfy { !$0.isHidden })
        #expect(composer.debugText == "Fix the login")
        #expect(composer.takeAttachments().count == 1)
        composer.setDraft("")
        composer.updateLayer()
        #expect(composer.layer?.backgroundColor != nil && composer.layer?.borderColor != nil)
        #expect(composer.debugPlaceholder == "Run the tests")
        #expect(!composer.sendButton.isHidden)

        // Gone for good: the pill says so, and the round button (Reconnect) stays.
        composer.setEnabled(false, reason: "This chat has ended")
        #expect(composer.debugPlaceholder == "This chat has ended")
        #expect(!composer.sendButton.isHidden)
    }

    @Test func editingAQueuedMessagePutsItAheadOfTheDraft() {
        let composer = ChatComposerView(frame: NSRect(x: 0, y: 0, width: 600, height: 48))
        composer.setDraft("typed")
        composer.edit(QueuedPrompt(text: "queued"))
        #expect(composer.debugText == "queued\n\ntyped")
    }

    /// Stop's arc orbits only in a window, while a turn runs.
    @Test func theOrbitRunsOnlyForStopInAWindow() {
        let button = ComposerSendButton()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(button)
        #expect(!button.debugOrbiting, "Send doesn't orbit")
        button.mode = .stop
        #expect(button.debugOrbiting == !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        button.mode = .send
        #expect(!button.debugOrbiting)
        button.mode = .stop
        button.removeFromSuperview()
        #expect(!button.debugOrbiting, "out of the window it stops")
    }
    #endif

    @Test(arguments: [
        (ComposerSendButton.Mode.send, "Send"),
        (.stop, "Stop"),
        (.reconnect, "Reconnect"),
    ])
    func theRoundButtonSaysWhatItDoes(mode: ComposerSendButton.Mode, label: String) {
        let button = ComposerSendButton()
        button.mode = mode
        #expect(button.accessibilityLabel() == label)
        #expect(button.accessibilityIdentifier() == "chat-send-stop")
    }
}

/// The send button wears the folder's sidebar color, with an arrow that reads on it.
@MainActor
struct ComposerSendColorTests {
    @Test(arguments: [("1f2937", NSColor.white), ("f4f1ea", NSColor.black)])
    func theArrowReadsOnTheSidebarColor(hex: String, ink: NSColor) {
        let accent = ComposerSendButton.accent(sidebarHex: hex, dark: false)
        #expect(accent.fill == NSColor.hex(hex))
        #expect(accent.ink == ink)
    }
}

/// Every theme, light and dark: what's read on what meets WCAG contrast, and
/// the dark header stays quiet.
@MainActor
struct ThemeContrastTests {
    private func luminance(_ c: NSColor) -> Double {
        guard let c = c.usingColorSpace(.sRGB) else { return 0 }
        func f(_ v: CGFloat) -> Double { v <= 0.03928 ? Double(v) / 12.92 : pow((Double(v) + 0.055) / 1.055, 2.4) }
        return 0.2126 * f(c.redComponent) + 0.7152 * f(c.greenComponent) + 0.0722 * f(c.blueComponent)
    }
    private func contrast(_ a: NSColor, _ b: NSColor) -> Double {
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    @Test(arguments: [true, false])
    func everyThemeIsReadable(dark: Bool) {
        let text = ThemeColors.base(dark: dark).text
        var problems: [String] = []
        for theme in SidebarTheme.all {
            let bar = NSColor.hex(RootProfile.mainBarTone(forIcon: theme.bright, dark: dark))
            let panel = NSColor.hex(RootProfile.mainTone(forIcon: theme.bright, dark: dark))
            if contrast(text, bar) < 4.5 { problems.append("\(theme.id) header \(contrast(text, bar))") }
            if contrast(text, panel) < 7 { problems.append("\(theme.id) panel \(contrast(text, panel))") }
            let send = ComposerSendButton.accent(sidebarHex: theme.deep, dark: dark)
            if contrast(send.ink, send.fill) < 3 { problems.append("\(theme.id) send \(contrast(send.ink, send.fill))") }
            let sidebar = NSColor.hex(theme.deep)
            let ink = sidebar.readableInk
            if contrast(ink, sidebar) < 4.5 { problems.append("\(theme.id) sidebar \(contrast(ink, sidebar))") }
        }
        #expect(problems.isEmpty, Comment(rawValue: problems.joined(separator: ", ")))
    }

    @Test func theDarkHeaderIsQuietInEveryTheme() {
        for theme in SidebarTheme.all {
            let bar = NSColor.hex(RootProfile.mainBarTone(forIcon: theme.bright, dark: true)).usingColorSpace(.sRGB)
            #expect((bar?.saturationComponent ?? 1) <= 0.26, "\(theme.id)")
            #expect((bar?.brightnessComponent ?? 1) <= 0.2, "\(theme.id)")
        }
    }

    @Test func aDarkSendButtonStandsOffADarkChat() {
        let sidebar = "1f2937"
        #expect(contrast(ComposerSendButton.accent(sidebarHex: sidebar, dark: true).fill, .hex("1f2230")) >= 1.7)
    }
}

/// Built-in caffeinate: on only while something's working, and only if wanted.
@MainActor
@Suite(.serialized)
struct KeepAwakeTests {
    @Test func holdsOnlyWhileWorking() throws {
        let suite = "SandshellKeepAwake-\(UUID().uuidString)"
        let saved = KeepAwake.defaults
        KeepAwake.defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            KeepAwake.defaults.removePersistentDomain(forName: suite)
            KeepAwake.defaults = saved
        }
        var working = true
        KeepAwake.shared.start { working }
        #expect(KeepAwake.isEnabled, "On unless turned off")
        #expect(KeepAwake.shared.isHolding)
        working = false
        KeepAwake.shared.update()
        #expect(!KeepAwake.shared.isHolding)
        working = true
        KeepAwake.isEnabled = false
        KeepAwake.shared.update()
        #expect(!KeepAwake.shared.isHolding, "Off means off")
    }
}


/// A running conversation's usage, read on from where the last read stopped.
struct ClaudeUsageSessionScanTests {
    private func line(_ message: String, request: String = "r1", output: Int = 5) -> String {
        #"{"type":"assistant","timestamp":"2026-11-17T01:00:00Z","requestId":"\#(request)","message":{"id":"\#(message)","model":"claude-opus-5-5","usage":{"input_tokens":10,"output_tokens":\#(output)}}}"#
    }

    private func messages(_ scan: ClaudeUsageStore.SessionScan?) -> Int {
        (scan?.days.values ?? [:].values).flatMap(\.values).reduce(0) { $0 + $1.messages }
    }

    @Test func itReadsOnlyWhatWasAddedAndCountsAStreamedReplyOnce() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "usage-scan-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let project = home.appending(path: ".claude/projects/-w")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let file = project.appending(path: "s1.jsonl")
        try Data((line("m1") + "\n" + line("m2") + "\n").utf8).write(to: file)

        let first = try #require(ClaudeUsageStore.readSession("s1", home: home, old: nil))
        #expect(messages(first) == 2)
        #expect(first.offset == (try Data(contentsOf: file)).count)

        // A streamed reply's line again (counted once), a new one, and half a line.
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        let half = line("m4")
        try handle.write(contentsOf: Data((line("m2") + "\n" + line("m3") + "\n" + half.prefix(40)).utf8))
        let second = try #require(ClaudeUsageStore.readSession("s1", home: home, old: first))
        #expect(messages(second) == 3, "m2 again isn't counted; the half line waits")
        try handle.write(contentsOf: Data((half.dropFirst(40) + "\n").utf8))
        try handle.close()
        let third = try #require(ClaudeUsageStore.readSession("s1", home: home, old: second))
        #expect(messages(third) == 4, "the rest of the line, read next time")
        #expect(ClaudeUsageStore.readSession("s1", home: home, old: third)?.offset == third.offset, "unchanged: as it was")
    }
}

/// Pasted images (and image files) shown as small pictures: in the composer's
/// chips, and in the message once it's sent.
struct ImageThumbnailTests {
    private func png(width: Int, height: Int) -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        return rep.representation(using: .png, properties: [:])!
    }

    @Test func aPastedImageGetsASmallPicture() throws {
        let pasted = ChatAttachment(kind: .image(data: png(width: 2000, height: 1000), mimeType: "image/png", name: "Pasted image.png"))
        let picture = try #require(ImageThumbnail.png(pasted).flatMap(NSBitmapImageRep.init(data:)))
        #expect(picture.pixelsWide == ImageThumbnail.maxPixels && picture.pixelsHigh == ImageThumbnail.maxPixels / 2)
        #expect(ChatComposerView.thumbnail(pasted) != nil, "its chip is a picture")
    }

    @Test func anImageFileGetsOneAndOtherFilesDont() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "thumbs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let image = dir.appending(path: "shot.png"), notes = dir.appending(path: "notes.md")
        try png(width: 100, height: 100).write(to: image)
        try Data("# notes".utf8).write(to: notes)
        #expect(ImageThumbnail.png(ChatAttachment(kind: .file(image))) != nil)
        #expect(ImageThumbnail.png(ChatAttachment(kind: .file(notes))) == nil)
        #expect(ChatComposerView.thumbnail(ChatAttachment(kind: .file(notes))) == nil, "a file's chip keeps its name")
    }

    @Test func aSentMessageSaysWhereItsImagesAre() {
        let session = UUID(), message = UUID()
        let item = RemoteWire.item(from: .user(id: message, text: "look", attachments: ["Pasted image.png", "notes.md"]),
                                   session: session)
        #expect(item.thumbs == [RemoteWire.imagePath(session: session, item: "user-\(message)", index: 0), ""])
        let plain = RemoteWire.item(from: .user(id: message, text: "look", attachments: ["notes.md"]), session: session)
        #expect(plain.thumbs == nil)
    }
}
