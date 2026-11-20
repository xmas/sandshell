import Foundation
import Testing
@testable import Sandshell

/// A message sent while Claude works goes into the running turn
/// (`_session/steering`), as in Claude Code — not into a queue until the turn
/// ends. Driven against `remote/fake-acp-agent.py`: no sandbox, no tokens.
@MainActor
struct ChatSteeringTests {
    private static let fakeAgent = URL(filePath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "remote/fake-acp-agent.py")

    private func chat(_ extra: [String] = []) throws -> ChatSession {
        try #require(FileManager.default.fileExists(atPath: Self.fakeAgent.path(percentEncoded: false)))
        let dir = FileManager.default.temporaryDirectory.appending(path: "sandshell-steering-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let chat = ChatSession(title: "Fake agent", agent: .claude, containerName: "steering-test",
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

    private func said(_ chat: ChatSession) -> String {
        chat.items.compactMap { if case .agentText(_, let t) = $0 { t } else { nil } }.joined(separator: "\n")
    }

    private func userMessages(_ chat: ChatSession) -> [String] {
        chat.items.compactMap { if case .user(_, let t, _) = $0 { t } else { nil } }
    }

    @Test func aMessageSentMidTurnIsReadAtOnce() async throws {
        let chat = try chat()
        defer { chat.close() }
        chat.start()
        try await wait("ready") { chat.phase == .ready }
        #expect(chat.submit(text: "slow", attachments: []))
        try await wait("working") { said(chat).contains("Working slowly") }

        #expect(chat.submit(text: "also check the tests", attachments: []))
        #expect(chat.queue.isEmpty, "Not queued behind the turn")
        #expect(userMessages(chat) == ["slow", "also check the tests"], "Shown in the transcript right away")
        try await wait("the agent read it") { said(chat).contains("Heard: also check the tests") }
        try await wait("the turn ended") { chat.phase == .ready }
        #expect(userMessages(chat) == ["slow", "also check the tests"], "Once, not again when the turn ends")
    }

    @Test func anAgentThatCantTakeItQueuesItForAfterTheTurn() async throws {
        let chat = try chat(["--no-steering"])
        defer { chat.close() }
        chat.start()
        try await wait("ready") { chat.phase == .ready }
        #expect(chat.submit(text: "slow", attachments: []))
        try await wait("working") { said(chat).contains("Working slowly") }

        #expect(chat.submit(text: "ping", attachments: []))
        try await wait("queued after the refusal") { !chat.queue.isEmpty }
        #expect(!chat.canSteer)
        #expect(userMessages(chat) == ["slow"], "Taken back out of the transcript while it waits")
        chat.cancel()
        try await wait("sent once the turn ended", seconds: 15) { said(chat).contains("pong: ping") }
        #expect(userMessages(chat) == ["slow", "ping"])
    }
}

/// A chat's start, step by step: what shows when it's slow or fails.
@MainActor
struct ChatStartStepsTests {
    private static let fakeAgent = URL(filePath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "remote/fake-acp-agent.py")

    private func chat(_ executable: String, _ arguments: [String]) throws -> ChatSession {
        let dir = FileManager.default.temporaryDirectory.appending(path: "sandshell-start-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let chat = ChatSession(title: "Claude", agent: .claude, containerName: "start-test",
                               workdir: dir.path, home: dir.path, sessionID: UUID())
        chat.launchOverride = (executable, arguments)
        return chat
    }

    private func wait(_ what: String, until done: () -> Bool) async throws {
        let end = Date().addingTimeInterval(10)
        while !done() {
            guard Date() < end else { Issue.record("Timed out waiting: \(what)"); throw CancellationError() }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @Test func aGoodStartSaysEachStepToReady() async throws {
        try #require(FileManager.default.fileExists(atPath: Self.fakeAgent.path(percentEncoded: false)))
        let chat = try chat("/usr/bin/python3", ["-I", Self.fakeAgent.path(percentEncoded: false)])
        defer { chat.close() }
        chat.start()
        try await wait("ready") { chat.phase == .ready }
        let steps = chat.startSteps.map(\.text)
        #expect(steps.first?.hasPrefix("Launching claude in “start-test”") == true)
        #expect(steps.contains("The agent answered") && steps.contains("The conversation is open"))
        #expect(steps.last?.hasPrefix("Ready (") == true)
        #expect(chat.startedOnce)
    }

    @Test func aFailedStartSaysWhatTheLaunchSaid() async throws {
        let chat = try chat("/bin/sh", ["-c", "echo 'sandshell: no sandbox called start-test' >&2; exit 3"])
        defer { chat.close() }
        chat.start()
        try await wait("closed") { if case .closed = chat.phase { true } else { false } }
        #expect(!chat.startedOnce)
        #expect(chat.startSteps.contains { $0.text.contains("no sandbox called start-test") && $0.isError })
        #expect(chat.startSteps.contains { $0.text.hasPrefix("The agent’s process ended (3)") && $0.isError })
        #expect(chat.startDetails.contains("Claude in “start-test”"), "Copy Details says which chat, where")
    }
}

/// Never just "Default": what Claude actually uses, by name.
struct ClaudeDefaultNameTests {
    @Test(arguments: [
        ("claude-opus-5-5", "Opus 5.5"), ("Opus 5.5 · Most capable for complex work", "Opus 5.5"),
        ("Use Sonnet 5 for everyday tasks", "Sonnet 5"), ("Opus", nil), ("", nil),
    ] as [(String, String?)])
    func aVersionedNameIsFoundInWhatTheAdapterSays(text: String, title: String?) {
        #expect(ClaudeModelName.versionedTitle(in: text) == title)
    }

    @Test func theRecommendedModelNamesTheDefault() {
        let option: JSONValue = [
            "id": "model", "currentValue": "opus",
            "_meta": ["jetbrains": ["air": ["version": 1, "recommendedValue": "opus"]]],
            "options": [["value": "opus", "name": "Opus", "description": "Opus 5.5 · Most capable"],
                        ["value": "sonnet", "name": "Sonnet", "description": "Sonnet 5.5 · Everyday"]],
        ]
        #expect(ChatSession.defaultModelTitle(option) == "Opus 5.5")
        let legacy: JSONValue = ["id": "model", "options": [["value": "default", "name": "Default", "description": "claude-fable-5-2"]]]
        #expect(ChatSession.defaultModelTitle(legacy) == "Fable 5.2", "an adapter that keeps a Default row says what it runs")
        #expect(ChatSession.defaultModelTitle(["id": "model", "options": []]) == nil)
    }

    @MainActor @Test func aDefaultRowSaysWhatItIs() {
        #expect(ClaudeChoosers.defaultTitle("Opus 5.5") == "Default (Opus 5.5)")
        #expect(ClaudeChoosers.defaultTitle(nil) == "Default", "not known yet")
    }
}
