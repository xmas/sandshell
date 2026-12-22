import AppKit
import Combine
import Testing
@testable import Sandshell

/// File ▸ Export Conversation… names the conversation after its own session
/// (e7q.96): not after the window's title, which is "<folder> — <the toolbar
/// pane's session>" and splits wrongly on a name with " — " in it.
@MainActor
struct ChatExportNameTests {
    /// Runs `body` with a chat (never started) in a scratch folder, cleaned up after.
    private func withChat(_ body: (ChatSessionView) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "chat-export-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.path(percentEncoded: false)
        let session = ChatSession(title: "Claude", containerName: "test-sandbox", workdir: path, home: path)
        try body(ChatSessionView(session: session))
    }

    @Test(arguments: [("Refactor — part 2", "Refactor — part 2.md"), ("src/main fixes", "src-main fixes.md"),
                      ("", "Conversation.md")])
    func namedAfterTheSession(name: String, fileName: String) throws {
        try withChat { chat in
            chat.sessionName = { name }
            #expect(chat.exportName.heading == name)
            #expect(chat.exportName.fileName == fileName)
            #expect(chat.session.markdownExport(sessionName: chat.exportName.heading).hasPrefix("# \(name)\n"))
        }
    }

    /// Before the pane wires it, or once the session's gone: the agent's name.
    @Test(arguments: [false, true])
    func withoutASessionNameItsTheAgents(wired: Bool) throws {
        try withChat { chat in
            if wired { chat.sessionName = { nil } }
            #expect(chat.exportName.heading == "Claude")
            #expect(chat.exportName.fileName == "Claude.md")
        }
    }
}

/// ⎋ in a chat with no turn running (in its transcript, say) goes on up the
/// responder chain: it crashed calling NSResponder's cancelOperation, which
/// is only declared.
@MainActor
struct ChatEscapeTests {
    final class Catcher: NSView {
        var cancelled = 0
        override func cancelOperation(_ sender: Any?) { cancelled += 1 }
    }

    @Test func escapeWithNoTurnGoesUpTheChain() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "chat-escape-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.path(percentEncoded: false)
        let chat = ChatSessionView(session: ChatSession(title: "Claude", containerName: "test-sandbox", workdir: path, home: path))
        let above = Catcher()
        above.addSubview(chat)
        chat.cancelOperation(nil)
        #expect(above.cancelled == 1)
        // With nothing above it: nothing happens (no crash).
        chat.removeFromSuperview()
        chat.cancelOperation(nil)
    }
}

/// An agent asking for a browser in a folder that hasn't allowed one: the
/// question shows above the chat's composer, not only in the browser beside it.
@MainActor
struct ChatBrowserQuestionTests {
    @Test func theCardFollowsTheQuestionAndAnswers() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "chat-browser-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.path(percentEncoded: false)
        let chat = ChatSessionView(session: ChatSession(title: "Claude", containerName: "test-sandbox", workdir: path, home: path))
        let asking = CurrentValueSubject<String?, Never>(nil)
        chat.session.watchBrowserQuestion(asking.eraseToAnyPublisher())
        #expect(!chat.isAskingForBrowser)
        asking.send("Code")
        #expect(chat.isAskingForBrowser)
        var answers: [Bool] = []
        chat.session.onBrowserAnswer = { answers.append($0) }
        let allow = try #require(Self.button("chat-browser-allow", in: chat))
        allow.performClick(nil)
        #expect(answers == [true])
        asking.send(nil)
        #expect(!chat.isAskingForBrowser)
    }

    static func button(_ id: String, in view: NSView) -> NSButton? {
        if let button = view as? NSButton, button.accessibilityIdentifier() == id { return button }
        for sub in view.subviews { if let found = button(id, in: sub) { return found } }
        return nil
    }
}
