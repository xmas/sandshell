import AppKit
import Combine
import Foundation
import Testing
import WebKit
@testable import Sandshell

/// Items and statuses for the suites in this file.
fileprivate enum Wire {
    static let session = UUID(uuidString: "6F1C2E0A-1B2C-4D5E-8F90-0123456789AB")!

    static func text(_ id: String, _ text: String) -> RemoteWire.Item {
        RemoteWire.Item(id: id, kind: .text, text: text)
    }

    static func status(_ phase: RemoteWire.Phase = .ready, queued: Int = 0) -> RemoteWire.Status {
        RemoteWire.Status(phase: phase, closedReason: nil, permission: nil, question: nil, modes: [],
                          currentMode: nil, usage: nil,
                          queue: (0..<queued).map { .init(id: "q\($0)", text: "later", files: []) })
    }

    static func patch(_ old: [RemoteWire.Item], _ new: [RemoteWire.Item],
                      _ oldStatus: RemoteWire.Status? = status(), _ newStatus: RemoteWire.Status = status()) -> RemoteWire.Patch? {
        RemoteWire.patch(session: session, from: old, to: new, oldStatus: oldStatus, newStatus: newStatus)
    }
}

// MARK: - Patches

struct RemoteWirePatchTests {
    @Test func nothingChangedIsNoPatch() {
        let items = [Wire.text("a", "hi")]
        #expect(Wire.patch(items, items) == nil)
    }

    @Test func appendedItemsAreUpsertsWithoutAnOrder() throws {
        let patch = try #require(Wire.patch([Wire.text("a", "hi")], [Wire.text("a", "hi"), Wire.text("b", "there")]))
        #expect(patch.upserts.map(\.id) == ["b"])
        #expect(patch.order == nil)
        #expect(patch.status == nil)
    }

    @Test func streamedTextChangesOneItem() throws {
        let patch = try #require(Wire.patch([Wire.text("a", "Hel")], [Wire.text("a", "Hello")]))
        #expect(patch.upserts == [Wire.text("a", "Hello")])
        #expect(patch.order == nil)
    }

    @Test(arguments: [
        // An item went.
        (["a", "b", "c"], ["a", "c"]),
        // One was put in before the end.
        (["a", "c"], ["a", "b", "c"]),
        // Everything's different.
        (["a"], ["b"]),
    ])
    func anyOtherOrderIsSentWhole(old: [String], new: [String]) throws {
        let patch = try #require(Wire.patch(old.map { Wire.text($0, $0) }, new.map { Wire.text($0, $0) }))
        #expect(patch.order == new)
    }

    @Test func statusAloneIsAPatch() throws {
        let items = [Wire.text("a", "hi")]
        let patch = try #require(Wire.patch(items, items, Wire.status(.ready), Wire.status(.running)))
        #expect(patch.upserts.isEmpty)
        #expect(patch.status?.phase == .running)
    }

    @Test func aFirstStatusIsAlwaysSent() throws {
        let patch = try #require(Wire.patch([], [], nil, Wire.status()))
        #expect(patch.status == Wire.status())
    }
}

// MARK: - From the chat's items

struct RemoteWireItemTests {
    @Test func imagesBecomeAddresses() {
        let id = UUID()
        let item = RemoteWire.item(from: .image(id: id, data: Data([1, 2, 3])), session: Wire.session)
        #expect(item.kind == .image)
        #expect(item.image == "/api/sessions/\(Wire.session.uuidString)/images/image-\(id.uuidString)/0")
    }

    @Test func aToolKeepsItsDiffsAndImageAddresses() throws {
        let call = ChatItem.ToolCall(id: "t1", title: "Edit a.swift", kind: "edit", status: "completed", output: "ok",
                                     diffs: [.init(path: "/a.swift", oldText: "x", newText: "y")],
                                     images: [Data([1]), Data([2])], input: "/a.swift")
        let item = RemoteWire.item(from: .tool(call), session: Wire.session)
        let tool = try #require(item.tool)
        #expect(item.id == "tool-t1")
        #expect(tool.diffs == [RemoteWire.Diff(path: "/a.swift", oldText: "x", newText: "y")])
        #expect(tool.images.count == 2)
        #expect(tool.images.last?.hasSuffix("/images/tool-t1/1") == true)
    }

    /// Claude's "I'll read A" → tool → "and B" in one API message: both texts
    /// carry the message's id. On the wire each needs its own, or a device
    /// keying its views by id shows only the second.
    @Test func aRepeatedIDGetsItsOwnOnTheWire() {
        let read = ChatItem.ToolCall(id: "t1", title: "Read A", kind: "read", status: "completed", output: "", diffs: [])
        let chat: [ChatItem] = [.agentText(id: "msg_1", text: "I'll read A"), .tool(read),
                                .agentText(id: "msg_1", text: "and B"), .thought(id: "msg_1", text: "Hmm"),
                                .agentText(id: "msg_1", text: "done")]
        let items = RemoteWire.items(chat, session: Wire.session)
        #expect(items.map(\.id) == ["text-msg_1", "tool-t1", "text-msg_1~2", "thought-msg_1", "text-msg_1~3"])
        #expect(items.map(\.text) == ["I'll read A", nil, "and B", "Hmm", "done"])
    }

    @Test func streamingTheRepeatOnlyTouchesIt() throws {
        let first: [ChatItem] = [.agentText(id: "msg_1", text: "I'll read A"), .agentText(id: "msg_1", text: "and")]
        let later: [ChatItem] = [.agentText(id: "msg_1", text: "I'll read A"), .agentText(id: "msg_1", text: "and B")]
        let patch = try #require(Wire.patch(RemoteWire.items(first, session: Wire.session),
                                            RemoteWire.items(later, session: Wire.session)))
        #expect(patch.upserts == [Wire.text("text-msg_1~2", "and B")])
        #expect(patch.order == nil)
    }

    @Test func imageLooksUpByAddress() {
        let id = UUID()
        let call = ChatItem.ToolCall(id: "t1", title: "Read", kind: "read", status: "completed", output: "",
                                     diffs: [], images: [Data([9])])
        let items: [ChatItem] = [.image(id: id, data: Data([7])), .tool(call)]
        #expect(RemoteWire.image(in: items, item: "image-\(id.uuidString)", index: 0) == Data([7]))
        #expect(RemoteWire.image(in: items, item: "tool-t1", index: 0) == Data([9]))
        #expect(RemoteWire.image(in: items, item: "tool-t1", index: 1) == nil)
        #expect(RemoteWire.image(in: items, item: "nope", index: 0) == nil)
    }

    @Test(.tags(.edgeCase)) func longTextIsCutShort() {
        let long = String(repeating: "x", count: RemoteWire.textLimit * 2)
        let clipped = RemoteWire.clip(long)
        #expect(clipped.hasSuffix("(cut short)"))
        #expect(clipped.filter { $0 == "x" }.count == RemoteWire.textLimit)
        #expect(RemoteWire.clip("short") == "short")
    }

    @Test func aPermissionKeepsItsRequestID() throws {
        let p = PendingPermission(id: .number(7), title: "Run `ls`?",
                                  options: [.init(id: "allow_once", name: "Allow", kind: "allow_once")])
        let wire = try #require(RemoteWire.permission(p))
        #expect(wire.id == JSONValue.number(7).compactString)
        #expect(wire.options.map(\.id) == ["allow_once"])
    }

    @Test(arguments: [("accept", true), ("decline", true), ("cancel", true), ("maybe", false)])
    func answerActions(action: String, known: Bool) {
        #expect((RemoteWire.answer(action, content: nil) != nil) == known)
    }

    @Test func stateRoundTripsAsJSON() throws {
        let state = RemoteWire.State(
            session: .init(id: Wire.session, name: "Fix the build", agent: "claude", agentName: "Claude", folder: "~/code",
                           phase: .running, waiting: nil, isCheck: false),
            status: Wire.status(.running, queued: 1), items: [Wire.text("a", "hi")], omitted: 3)
        let data = try JSONEncoder().encode(state)
        #expect(try JSONDecoder().decode(RemoteWire.State.self, from: data) == state)
    }
}

// MARK: - The session's switch

struct RemoteSessionFlagTests {
    @Test func offIsNotWritten() throws {
        let s = Session(folderID: UUID(), agent: .claude, name: "x", order: 0, workdir: "/w", isChat: true)
        let json = String(decoding: try JSONEncoder().encode(s), as: UTF8.self)
        #expect(!json.contains("\"remote\""))
    }

    @Test func onRoundTrips() throws {
        var s = Session(folderID: UUID(), agent: .claude, name: "x", order: 0, workdir: "/w", isChat: true)
        s.isRemote = true
        let back = try JSONDecoder().decode(Session.self, from: try JSONEncoder().encode(s))
        #expect(back.isRemote)
    }
}

// MARK: - Feed: what a chat's devices are sent next

struct RemoteWireFeedTests {
    private static func text(_ id: String, _ text: String) -> ChatItem { .agentText(id: id, text: text) }
    private static func tool(_ id: String, _ status: String) -> ChatItem {
        .tool(.init(id: id, title: "Read", kind: "read", status: status, output: "", diffs: []))
    }

    private func started(_ items: [ChatItem]) -> RemoteWire.Feed {
        var feed = RemoteWire.Feed(session: Wire.session)
        _ = feed.state(items, status: Wire.status())
        return feed
    }

    @Test func streamingSendsOnlyTheItemThatGrew() throws {
        var feed = started([Self.text("a", "Hi"), Self.tool("t1", "completed"), Self.text("b", "Hel")])
        let patchResult = feed.patch([Self.text("a", "Hi"), Self.tool("t1", "completed"), Self.text("b", "Hello")],
                                            status: Wire.status())
        let patch = try #require(patchResult)
        #expect(patch.upserts.isEmpty)
        #expect(patch.appends == [.init(id: "text-b", text: "lo")], "only what the reply grew by")
        #expect(patch.order == nil)
        #expect(patch.base == 1)
        #expect(patch.rev == 2)
    }

    @Test(arguments: [("Hello", "Help"), ("Hello", "Hell")])
    func aReplyThatChangedOtherwiseGoesWhole(was: String, now: String) throws {
        var feed = started([Self.text("b", was)])
        let patchResult = feed.patch([Self.text("b", now)], status: Wire.status())
        let patch = try #require(patchResult)
        #expect(patch.appends == nil)
        #expect(patch.upserts == [Wire.text("text-b", now)])
    }

    @Test func aToolUpdateAndANewItemGoTogether() throws {
        var feed = started([Self.tool("t1", "pending")])
        let patchResult = feed.patch([Self.tool("t1", "completed"), Self.text("a", "Done")], status: Wire.status())
        let patch = try #require(patchResult)
        #expect(patch.upserts.map(\.id) == ["tool-t1", "text-a"])
        #expect(patch.upserts.first?.tool?.status == "completed")
        #expect(patch.order == nil)
    }

    @Test func nothingChangedIsNoPatchAndNoNewRevision() {
        let items = [Self.text("a", "Hi")]
        var feed = started(items)
        let again = feed.patch(items, status: Wire.status())
        #expect(again == nil)
        #expect(feed.rev == 1)
        let joined = feed.state(items, status: Wire.status())
        #expect(joined.rev == 1, "A device joining doesn't put the others behind")
    }

    @Test func eachPatchFollowsOnFromTheLast() throws {
        var feed = started([])
        let firstResult = feed.patch([Self.text("a", "1")], status: Wire.status())
        let first = try #require(firstResult)
        let secondResult = feed.patch([Self.text("a", "12")], status: Wire.status())
        let second = try #require(secondResult)
        #expect(second.base == first.rev)
    }

    @Test(arguments: [
        // A reload emptied the chat.
        ([String](), [String]()),
        // An item went from the middle.
        (["a", "c"], ["text-a", "text-c"]),
        // A retry replaced the last reply.
        (["a", "b", "x"], ["text-a", "text-b", "text-x"]),
    ])
    func anyOtherChangeSendsTheOrderWhole(newIDs: [String], order: [String]) throws {
        var feed = started(["a", "b", "c"].map { Self.text($0, $0) })
        let patchResult = feed.patch(newIDs.map { Self.text($0, $0) }, status: Wire.status())
        let patch = try #require(patchResult)
        #expect(patch.order == order)
        #expect(feed.items.map(\.id) == order)
    }

    @Test func repeatedIDsStayUniqueAcrossPatches() throws {
        var feed = started([Self.text("m", "Before"), Self.tool("t1", "completed")])
        let patchResult = feed.patch([Self.text("m", "Before"), Self.tool("t1", "completed"), Self.text("m", "Aft")],
                                            status: Wire.status())
        let patch = try #require(patchResult)
        #expect(patch.upserts.map(\.id) == ["text-m~2"])
        let nextResult = feed.patch([Self.text("m", "Before"), Self.tool("t1", "completed"), Self.text("m", "After")],
                                           status: Wire.status())
        let next = try #require(nextResult)
        #expect(next.appends == [.init(id: "text-m~2", text: "er")], "The repeat keeps its id as it streams")
    }

    @Test func theStatusAloneCanGoWhileItemsAreHeld() throws {
        var feed = started([Self.text("a", "Hi")])
        let patchResult = feed.patch(status: Wire.status(.running))
        let patch = try #require(patchResult)
        #expect(patch.upserts.isEmpty)
        #expect(patch.status?.phase == .running)
        #expect(patch.base == 1)
        let same = feed.patch(status: Wire.status(.running))
        #expect(same == nil)
    }

    @Test func theStateMatchesWhatItemsGives() {
        let chat: [ChatItem] = [Self.text("m", "a"), Self.tool("t", "completed"), Self.text("m", "b")]
        var feed = RemoteWire.Feed(session: Wire.session)
        let state = feed.state(chat, status: Wire.status())
        #expect(state.items == RemoteWire.items(chat, session: Wire.session))
    }
}

// MARK: - Borrowed from AHP: send answers, Needs You, earlier messages

struct RemoteItemLimitTests {
    @Test(arguments: [(nil, 300), ("", 300), ("abc", 300), ("0", 300), ("-4", 300), ("1", 1), ("600", 600),
                      ("999999", RemoteWire.maxItemLimit)] as [(String?, Int)])
    func whatADeviceMayAskFor(asked: String?, limit: Int) {
        #expect(RemoteWire.itemLimit(asked) == limit)
    }

    @Test func aStateCarriesTheLastItemsAndCountsTheRest() {
        let all = (1...5).map { Wire.text("i\($0)", "\($0)") }
        let summary = RemoteWire.SessionSummary(id: Wire.session, name: "x", agent: "claude", agentName: "Claude",
                                                folder: "~", phase: .ready, waiting: nil, isCheck: false)
        let tail = RemoteWire.State(session: summary, status: Wire.status(), items: all, limit: 2, rev: 7)
        #expect(tail.items.map(\.id) == ["i4", "i5"] && tail.omitted == 3 && tail.rev == 7)
        let everything = RemoteWire.State(session: summary, status: Wire.status(), items: all, limit: 300)
        #expect(everything.items == all && everything.omitted == 0)
    }
}

struct RemoteNeedsYouTests {
    private func summary(permission: RemoteWire.Permission? = nil) -> RemoteWire.SessionSummary {
        RemoteWire.SessionSummary(id: Wire.session, name: "x", agent: "claude", agentName: "Claude", folder: "~",
                                  phase: .running, waiting: permission?.title, isCheck: false, permission: permission)
    }

    @Test func aSummaryCarriesWhatItAsks() throws {
        let p = RemoteWire.Permission(id: "7", title: "Run `ls`?", options: [.init(id: "allow", name: "Allow", kind: "allow_once")])
        let back = try JSONDecoder().decode(RemoteWire.SessionSummary.self, from: JSONEncoder().encode(summary(permission: p)))
        #expect(back.permission == p && back.question == nil)
    }

    @Test func nothingAskedIsNotWritten() throws {
        let json = String(decoding: try JSONEncoder().encode(summary()), as: UTF8.self)
        #expect(!json.contains("permission") && !json.contains("question"))
    }

    @Test func aSendsAnswerLeavesOutWhatItDoesntSay() throws {
        let json = String(decoding: try JSONEncoder().encode(RemoteWire.Sent(item: "user-1")), as: UTF8.self)
        #expect(json.contains("\"item\":\"user-1\"") && !json.contains("queued"))
    }
}

/// A device's send is answered with the message it made (or queued), and
/// the same message sent again goes once. Against `remote/fake-acp-agent.py`.
@MainActor
struct RemoteSendTests {
    private static let fakeAgent = URL(filePath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "remote/fake-acp-agent.py")

    private func chat(_ extra: [String] = []) throws -> ChatSession {
        try #require(FileManager.default.fileExists(atPath: Self.fakeAgent.path(percentEncoded: false)))
        let dir = FileManager.default.temporaryDirectory.appending(path: "sandshell-remote-send-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let chat = ChatSession(title: "Fake agent", agent: .claude, containerName: "remote-send-test",
                               workdir: dir.path, home: dir.path, sessionID: UUID())
        chat.launchOverride = ("/usr/bin/python3", ["-I", Self.fakeAgent.path(percentEncoded: false)] + extra)
        return chat
    }

    private func wait(_ what: String, seconds: Double = 10, until done: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !done() {
            guard Date() < end else { Issue.record("Timed out waiting: \(what)"); throw CancellationError() }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func userIDs(_ chat: ChatSession) -> [String] {
        chat.items.compactMap { if case .user = $0 { $0.id } else { nil } }
    }

    @Test func aSendNamesTheMessageItMade() async throws {
        let chat = try chat()
        defer { chat.close() }
        chat.start()
        try await wait("ready") { chat.phase == .ready }
        let sent = try RemoteHub.send(chat, text: "hello", images: [])
        #expect(sent.item != nil && sent.item == userIDs(chat).last && sent.queued == nil)
        #expect(RemoteWire.items(chat.items, session: chat.feedID).contains { $0.id == sent.item && $0.kind == .user },
                "the id a device sees in the items")
    }

    @Test func aSendBehindATurnSaysItsQueued() async throws {
        let chat = try chat(["--no-steering"])
        defer { chat.close() }
        chat.start()
        try await wait("ready") { chat.phase == .ready }
        #expect(chat.submit(text: "slow", attachments: []))
        try await wait("working") { chat.phase == .running }
        // The agent refuses steering once; from then on, messages queue.
        _ = try RemoteHub.send(chat, text: "first", images: [])
        try await wait("the steer refused") { !chat.canSteer && !chat.queue.isEmpty }
        let sent = try RemoteHub.send(chat, text: "second", images: [])
        #expect(sent.queued == true && sent.item == nil)
    }

    @Test func theSameMessageSentAgainGoesOnce() async throws {
        let chat = try chat()
        defer { chat.close() }
        chat.start()
        try await wait("ready") { chat.phase == .ready }
        let log = RemoteHub.SendLog()
        let first = try log.send(chat, text: "hello", images: [], client: "page-1")
        try await wait("the reply") { chat.phase == .ready }
        let again = try log.send(chat, text: "hello", images: [], client: "page-1")
        #expect(again == first)
        #expect(userIDs(chat).count == 1, "sent once")
        let other = try log.send(chat, text: "hello", images: [], client: "page-2")
        #expect(other.item != first.item && userIDs(chat).count == 2, "another message is another send")
    }

    @Test func aPostedSendIsAnsweredWithItsItem() async throws {
        let chat = try chat()
        defer { chat.close() }
        chat.start()
        try await wait("ready") { chat.phase == .ready }
        let sends = RemoteHub.SendLog()
        let body = Data(#"{"text": "hello", "client": "page-1"}"#.utf8)
        let reply = RemoteRoutes.command("send", body: body, sends: sends) { () throws(RemoteHub.CommandError) in chat }
        #expect(reply.status == 200)
        let sent = try JSONDecoder().decode(RemoteWire.Sent.self, from: reply.body)
        #expect(sent.ok && sent.item == userIDs(chat).last)
        try await wait("the reply") { chat.phase == .ready }
        let again = RemoteRoutes.command("send", body: body, sends: sends) { () throws(RemoteHub.CommandError) in chat }
        #expect(try JSONDecoder().decode(RemoteWire.Sent.self, from: again.body) == sent, "the same answer")
        #expect(userIDs(chat).count == 1, "sent once")
    }

    /// `&` runs on the Mac: a device's send is refused before anything runs.
    /// (The window's, `onMac`, goes through after its own confirmation.)
    @Test func aDeviceCantRunMacCommands() throws {
        let chat = try chat()
        defer { chat.close() }
        let reply = RemoteRoutes.command("send", body: Data(#"{"text": "& ls"}"#.utf8)) { () throws(RemoteHub.CommandError) in chat }
        #expect(reply.status == 400)
        #expect(chat.items.isEmpty, "nothing ran")
    }

    /// A device answers for the chat's own sandbox; what outlasts the chat — a
    /// browser for the folder's agents, a host for every sandbox — is the Mac's.
    @Test func aDeviceAnswersForItsChatOnly() throws {
        let chat = try chat()
        defer { chat.close() }
        func post(_ name: String, _ json: String, onMac: Bool = false) -> Int {
            RemoteRoutes.command(name, body: Data(json.utf8), onMac: onMac) { () throws(RemoteHub.CommandError) in chat }.status
        }
        #expect(post("browser", #"{"allow": false}"#) == 409, "nobody asked")
        #expect(post("reconnect", "{}") == 409 && post("sendAgain", "{}") == 409)
        var browser: [Bool] = [], network: [NetworkAnswer] = []
        chat.onBrowserAnswer = { browser.append($0) }
        chat.onNetworkAnswer = { network.append($1) }
        chat.watchBrowserQuestion(Just("Code").eraseToAnyPublisher())
        chat.watchNetworkRequests(Just([NetworkRequest(id: "n1", sandbox: "agate", target: "a.com:443", detail: "", options: [])]).eraseToAnyPublisher())
        #expect(post("browser", #"{"allow": true}"#) == 400 && browser.isEmpty)
        #expect(post("browser", #"{"allow": false}"#) == 200 && browser == [false])
        #expect(post("browser", #"{"allow": true}"#, onMac: true) == 200 && browser == [false, true])
        #expect(post("network", #"{"request": "n1", "answer": "allowEverywhere"}"#) == 400)
        #expect(post("network", #"{"request": "n1", "answer": "blockEverywhere"}"#) == 400)
        #expect(post("network", #"{"request": "other", "answer": "allow"}"#) == 409, "another sandbox's isn't this chat's")
        #expect(network.isEmpty)
        #expect(post("network", #"{"request": "n1", "answer": "allow"}"#) == 200 && network == [.allow])
        #expect(post("network", #"{"request": "n1", "answer": "allowForNow"}"#) == 200)
        #expect(post("network", #"{"request": "n1", "answer": "block"}"#) == 200)
        #expect(post("network", #"{"request": "n1", "answer": "allowEverywhere"}"#, onMac: true) == 200)
        #expect(network == [.allow, .allowForNow, .block, .allowEverywhere])
    }

    /// A queued message edited from a device comes back whole, or stays queued.
    @Test func aQueuedMessageComesBackWithWhatItHad() throws {
        let chat = try chat()
        defer { chat.close() }
        func edit(_ i: Int) -> HTTPServer.Response {
            let body = Data(#"{"id": "\#(chat.queue.items[i].id.uuidString)", "edit": true}"#.utf8)
            return RemoteRoutes.command("unqueue", body: body) { () throws(RemoteHub.CommandError) in chat }
        }
        let mentioned = ChatAttachment(kind: .file(URL(filePath: chat.workdir).appending(path: "docs/a.md")))
        chat.debugQueue("read @docs/a.md", attachments: [mentioned, ChatAttachment(kind: .image(data: Data("p".utf8), mimeType: "image/png", name: "p.png"))])
        chat.debugQueue("and this", attachments: [ChatAttachment(kind: .file(URL(filePath: "/nonexistent/mac.pdf")))])
        #expect(RemoteWire.Status(chat).queue.map(\.files) == [["a.md", "p.png"], ["mac.pdf"]])
        #expect(edit(1).status == 400, "a device can't hold the Mac's files")
        #expect(chat.queue.items.count == 2, "so it stays")
        let back = try JSONDecoder().decode(RemoteWire.Unqueued.self, from: edit(0).body)
        #expect(back.text == "read @docs/a.md" && back.files == ["docs/a.md"])
        #expect(back.images == [.init(name: "p.png", mimeType: "image/png", data: Data("p".utf8).base64EncodedString())])
        #expect(chat.queue.items.map(\.text) == ["and this"])
    }

    /// A start that failed says how far it got; one that's going, nothing yet.
    @Test func aFailedStartIsOnTheWire() {
        let chat = ChatSession(title: "Claude", containerName: "agate", workdir: "/nonexistent/work", home: "/nonexistent/home")
        #expect(RemoteWire.Status(chat).start == nil)
        chat.debugFailStart("no such sandbox")
        let start = RemoteWire.Status(chat).start
        #expect(start?.failed == true && start?.title == "Claude didn’t start")
        #expect(start?.steps.last?.detail == "no such sandbox" && start?.steps.last?.isError == true)
        #expect(start?.details.contains("no such sandbox") == true)
    }

    /// `@` mentions from a page go as files only from inside the chat's folder.
    @Test func mentionsStayInTheChatsFolder() throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "mentions-\(UUID().uuidString)")
        let folder = base.appending(path: "work")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try Data("in".utf8).write(to: folder.appending(path: "in.txt"))
        try Data("out".utf8).write(to: base.appending(path: "out.txt"))
        try FileManager.default.createSymbolicLink(at: folder.appending(path: "link.txt"), withDestinationURL: base.appending(path: "out.txt"))
        let chat = ChatSession(title: "Claude", containerName: "none", workdir: folder.path, home: base.path)
        let names = RemoteHub.mentioned(["in.txt", "../out.txt", "link.txt", "gone.txt", "", "/etc/hosts"], in: chat).map(\.displayName)
        #expect(names == ["in.txt"])
    }

    /// One draft for every page; sending it clears it, and a page can't speak as the Mac.
    @Test func aPagesDraftIsTheChats() throws {
        let chat = try chat()
        defer { chat.close() }
        func post(_ json: String) -> Int {
            RemoteRoutes.command("draft", body: Data(json.utf8)) { () throws(RemoteHub.CommandError) in chat }.status
        }
        #expect(post(#"{"text": "half a", "by": "phone"}"#) == 200)
        #expect(chat.draft == ChatDraftText(text: "half a", by: "phone") && RemoteWire.Status(chat).draft == chat.draft)
        #expect(post(#"{"text": "x", "by": "mac"}"#) == 400 && chat.draft.text == "half a")
        #expect(RemoteRoutes.command("send", body: Data(#"{"text": "half a"}"#.utf8)) { () throws(RemoteHub.CommandError) in chat }.status == 200)
        #expect(chat.draft.text.isEmpty)
    }

    @Test func commandsAreFoundByNameTheOnesItStartsFirst() {
        let all = ["prereview", "review", "compact", "rewind"].map { ChatSession.Command(name: $0, description: "", hint: nil) }
        #expect(ChatSession.Command.matches(all, query: "Re").map(\.name) == ["review", "rewind", "prereview"])
        #expect(ChatSession.Command.matches(all, query: "").count == 4)
        #expect(ChatSession.Command.matches(all, query: "zz").isEmpty)
    }

    /// Claude's model is the Mac's chooser (a relaunch), not the agent's list:
    /// the `model` command is for other agents' own models.
    @Test func aClaudeChatsModelIsntTheAgentsList() throws {
        let chat = try chat()
        defer { chat.close() }
        let reply = RemoteRoutes.command("model", body: Data(#"{"model": "opus"}"#.utf8)) { () throws(RemoteHub.CommandError) in chat }
        #expect(reply.status == 400)
        #expect(RemoteWire.Status(chat).models.isEmpty && RemoteWire.Status(chat).currentModel == nil)
        let bad = RemoteRoutes.command("model", body: Data("{}".utf8)) { () throws(RemoteHub.CommandError) in chat }
        #expect(bad.status == 400, "no model named")
    }

    /// Claude's chooser on the wire only where a window applies a pick; the
    /// pick goes through the window's own path (`applyClaudeModel`), the
    /// chooser showing it until the relaunch.
    @Test func claudesModelIsPickedThroughTheWindow() throws {
        let chat = try chat()
        defer { chat.close() }
        #expect(RemoteWire.Status(chat).claude == nil, "no window: nothing to offer")
        #expect(RemoteRoutes.command("claudeModel", body: Data(#"{"model": ""}"#.utf8)) { () throws(RemoteHub.CommandError) in chat }.status == 400)
        var applied: [String?] = []
        chat.applyClaudeModel = { applied.append($0) }
        chat.applyClaudeEffort = { applied.append("effort:" + ($0 ?? "default")) }
        let chooser = try #require(RemoteWire.Status(chat).claude)
        #expect(chooser.models.first?.id == "" && chooser.models.first?.name.hasPrefix("Default") == true)
        #expect(chooser.efforts.map(\.id).contains("high") && chooser.currentEffort == "")
        let id = try #require(chooser.models.dropFirst().first?.id)
        #expect(RemoteRoutes.command("claudeModel", body: Data(#"{"model": "\#(id)"}"#.utf8)) { () throws(RemoteHub.CommandError) in chat }.status == 200)
        #expect(applied == [id])
        #expect(chat.pendingModel == .some(id) && RemoteWire.Status(chat).claude?.currentModel == id, "shown until the relaunch")
        #expect(RemoteRoutes.command("claudeModel", body: Data(#"{"model": "two words"}"#.utf8)) { () throws(RemoteHub.CommandError) in chat }.status == 400)
        #expect(RemoteRoutes.command("claudeEffort", body: Data(#"{"effort": "high"}"#.utf8)) { () throws(RemoteHub.CommandError) in chat }.status == 200)
        #expect(RemoteRoutes.command("claudeEffort", body: Data(#"{"effort": "ludicrous"}"#.utf8)) { () throws(RemoteHub.CommandError) in chat }.status == 400)
        #expect(applied == [id, "effort:high"])
    }

    /// The chooser's Account section, as the window's menu has it.
    @Test(arguments: [
        (AgentAccount(email: "a@b.com", organization: "Acme", plan: "team", how: "OAuth"), ["a@b.com", "Acme · team · OAuth"]),
        (AgentAccount(how: "API key"), ["API key"]),
    ])
    func accountLines(account: AgentAccount, lines: [String]) {
        #expect(account.chooserLines == lines)
    }
}

/// A folder's color on devices: worked out on the Mac, worn by the page's list and Send.
@MainActor
struct RemoteFolderColorTests {
    private static func profile(_ color: String) -> RootProfile {
        RootProfile(path: "/tmp/x", icon: "folder.fill", colorHex: color, sidebarHex: RootProfile.sidebarTone(forIcon: color))
    }

    private static func summary(_ name: String, _ color: String?) -> RemoteWire.SessionSummary {
        RemoteWire.SessionSummary(id: UUID(), name: name, agent: "claude", agentName: "Claude", folder: "~/Code/\(name)",
                                  phase: .ready, waiting: nil, isCheck: false,
                                  color: color.map { RemoteWire.FolderColors(profile($0)) })
    }

    @Test(arguments: RootProfile.colors)
    func itsTheWindowsOwnColors(color: String) {
        let profile = Self.profile(color)
        let colors = RemoteWire.FolderColors(profile)
        for (shades, dark) in [(colors.light, false), (colors.dark, true)] {
            let desk = DeskColors(sidebarHex: profile.sidebarHex, dark: dark)
            #expect([shades.ground, shades.ink, shades.dim] == [desk.side, desk.ink, desk.dim].map { "#" + $0.hexString })
            #expect(NSColor.hex(shades.ink).contrast(with: .hex(shades.ground)) >= 4.5)
        }
    }

    /// The page's files, as the Mac's server gives them; its API isn't there.
    private final class Files: NSObject, WKURLSchemeHandler {
        func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
            guard let url = task.request.url, let root = RemoteRoutes.webRoot else { return }
            let name = url.path.hasPrefix("/s/") || url.path == "/" ? "index.html" : url.lastPathComponent
            guard let data = try? Data(contentsOf: root.appending(path: name)) else {
                return task.didFailWithError(URLError(.fileDoesNotExist))
            }
            let type = name.hasSuffix("js") ? "text/javascript" : name.hasSuffix("css") ? "text/css"
                : name.hasSuffix("svg") ? "image/svg+xml" : "text/html"
            task.didReceive(URLResponse(url: url, mimeType: type, expectedContentLength: data.count, textEncodingName: "utf-8"))
            task.didReceive(data)
            task.didFinish()
        }
        func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
    }

    /// The page as a device has it (no window's bridge), given the Mac's events.
    @Test(arguments: [false, true])
    func theListWearsTheOpenChatsFolder(dark: Bool) async throws {
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(Files(), forURLScheme: "device")
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 1000, height: 420), configuration: configuration)
        let window = NSWindow(contentRect: web.frame.offsetBy(dx: -6000, dy: 0), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView!.addSubview(web)
        window.collectionBehavior = .transient   // not in Mission Control
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.close() }
        func value(_ script: String) async -> String { (try? await web.evaluateJavaScript(script)) as? String ?? "" }

        let blue = Self.summary("sandshell", RootProfile.colors[0]), other = Self.summary("notes", RootProfile.colors[9])
        web.load(URLRequest(url: try #require(URL(string: "device://mac/s/\(blue.id.uuidString)"))))
        let end = Date().addingTimeInterval(10)
        while await value("typeof window.sandshellReceive + (state.current || '')") != "function" + blue.id.uuidString, Date() < end {
            try await Task.sleep(for: .milliseconds(50))
        }
        func list(_ sessions: [RemoteWire.SessionSummary]) async throws {
            let json = String(decoding: try JSONEncoder().encode(sessions), as: UTF8.self)
            _ = try await web.evaluateJavaScript("window.sandshellReceive('sessions', \(json)); true")
        }
        func css(_ hex: String) -> String {
            let c = NSColor.hex(hex)
            return "rgb(\([c.redComponent, c.greenComponent, c.blueComponent].map { String(Int(($0 * 255).rounded())) }.joined(separator: ", ")))"
        }
        let ground = "getComputedStyle(document.getElementById('list-pane')).backgroundColor"
        func shades(_ s: RemoteWire.SessionSummary) throws -> RemoteWire.FolderColors.Shades {
            let color = try #require(s.color)
            return dark ? color.dark : color.light
        }

        try await list([other, blue])
        #expect(await value(ground) == css(try shades(blue).ground), "the open chat's folder")
        #expect(await value("getComputedStyle(document.getElementById('send')).getPropertyValue('--send-fill').trim()") == (try shades(blue).sendFill))
        #expect(await value("[...document.querySelectorAll('.sessions .tile')].map(t => getComputedStyle(t).backgroundColor).join('|')")
                == (try [other, blue].map { css(try shades($0).tile) }.joined(separator: "|")), "each row its own folder's")
        _ = await value("go('/'); ''")
        #expect(await value(ground) == "rgba(0, 0, 0, 0)", "none open, several folders: plain")
        try await list([blue])
        #expect(await value(ground) == css(try shades(blue).ground), "all of one folder: its color")
        try await list([Self.summary("check", nil)])
        #expect(await value(ground) == "rgba(0, 0, 0, 0)", "no color sent: plain")
    }
}
