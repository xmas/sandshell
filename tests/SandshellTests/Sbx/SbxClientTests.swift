import Foundation
import Testing
@testable import Sandshell

// Tests for the parts of `SbxClient` (Sbx/SbxClient.swift) that run without
// `sbx`: reading a command's output pipes, and whether a sandbox can be rebuilt.

// MARK: - Output pipes

/// `DataBox.drain` is what `run` reads a command's stdout and stderr with,
/// from the readability handler and once more after the command exits.
struct SbxClientPipeDrainTests {
    @Test("Reads what the pipe holds without waiting for the writer to close it", .timeLimit(.minutes(1)))
    func readsBufferedBytesWhileTheWriterIsOpen() throws {
        let pipe = Pipe()
        let box = SbxClient.DataBox()
        try pipe.fileHandleForWriting.write(contentsOf: Data(#"[{"name":"ws-claude"}]"#.utf8))

        let open = box.drain(pipe.fileHandleForReading)

        #expect(open, "A daemon holding the write end open mustn't read as end of file")
        #expect(box.data == Data(#"[{"name":"ws-claude"}]"#.utf8), "The last chunk isn't dropped at exit")
    }

    @Test("Reports end of file once the writer has closed and the pipe is empty", .timeLimit(.minutes(1)))
    func reportsEndOfFile() throws {
        let pipe = Pipe()
        let box = SbxClient.DataBox()
        try pipe.fileHandleForWriting.write(contentsOf: Data("done\n".utf8))
        try pipe.fileHandleForWriting.close()

        #expect(box.drain(pipe.fileHandleForReading) == false)
        #expect(box.data == Data("done\n".utf8), "Bytes written before the close are still read")
        #expect(box.drain(pipe.fileHandleForReading) == false, "Draining again at end of file adds nothing")
        #expect(box.data == Data("done\n".utf8))
    }

    @Test("Successive drains append in order", .timeLimit(.minutes(1)))
    func drainsAccumulate() throws {
        let pipe = Pipe()
        let box = SbxClient.DataBox()

        #expect(box.drain(pipe.fileHandleForReading), "An empty pipe whose writer is open has nothing yet")
        try pipe.fileHandleForWriting.write(contentsOf: Data("first ".utf8))
        box.drain(pipe.fileHandleForReading)
        try pipe.fileHandleForWriting.write(contentsOf: Data("second".utf8))
        box.drain(pipe.fileHandleForReading)

        #expect(String(data: box.data, encoding: .utf8) == "first second")
    }
}

// MARK: - Lifecycle socket

/// An HTTP server on a unix socket in the temporary directory that answers
/// one request with `body`, standing in for sbx's lifecycle socket.
fileprivate final class OneShotSocketServer: Sendable {
    let path: String
    private let listener: Int32

    init(body: String) throws {
        path = FileManager.default.temporaryDirectory
            .appending(path: "sbx-\(UUID().uuidString.prefix(8)).sock").path(percentEncoded: false)
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(listener >= 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        try #require(pathBytes.count < MemoryLayout.size(ofValue: address.sun_path), "Socket path too long: \(path)")
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: pathBytes) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        try #require(bound == 0 && listen(listener, 1) == 0)

        let response = Array(("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
            + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body).utf8)
        Thread.detachNewThread { [listener] in
            var ready = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard poll(&ready, 1, 30_000) == 1 else { return }
            let client = accept(listener, nil, nil)
            guard client >= 0 else { return }
            defer { close(client) }
            var request = [UInt8](repeating: 0, count: 4096)
            _ = read(client, &request, request.count)   // curl's GET fits in one read
            var sent = 0
            while sent < response.count {
                let n = response[sent...].withUnsafeBytes { write(client, $0.baseAddress, $0.count) }
                guard n > 0 else { return }
                sent += n
            }
        }
    }

    deinit {
        close(listener)
        unlink(path)
    }
}

/// `inspectExecLifecycle` / `activeExecIDs` read sbx's lifecycle socket with
/// `curl`, awaiting it rather than blocking the actor.
struct SbxClientLifecycleSocketTests {
    @Test("An exec's state is read from the socket", .timeLimit(.minutes(1)))
    func execStateIsRead() async throws {
        let server = try OneShotSocketServer(body: #"{"ID":"e1","Running":true,"Pid":42,"ExitCode":0}"#)

        let state = try #require(await SbxClient().inspectExecLifecycle(id: "e1", socketPath: server.path))

        #expect(state.id == "e1")
        #expect(state.running)
        #expect(state.pid == 42)
    }

    @Test("A response bigger than a pipe's buffer is read whole", .timeLimit(.minutes(1)))
    func largeResponseIsReadWhole() async throws {
        let padding = String(repeating: "x", count: 256 * 1024)
        let server = try OneShotSocketServer(body: #"{"ExecIDs":["e1","e2"],"Padding":"\#(padding)"}"#)

        let ids = await SbxClient().activeExecIDs(containerName: "ws-claude", socketPath: server.path)

        #expect(ids == ["e1", "e2"])
    }

    @Test("No socket, no answer", .tags(.edgeCase))
    func missingSocketIsNil() async {
        let path = FileManager.default.temporaryDirectory.appending(path: "sbx-missing-\(UUID().uuidString).sock")
        #expect(await SbxClient().inspectExecLifecycle(id: "e1", socketPath: path.path(percentEncoded: false)) == nil)
    }
}

// MARK: - Rebuilding

struct SbxClientRecreateTests {
    @Test("A builtin agent's sandbox can always be recreated", arguments: AgentKind.builtins)
    func builtinsCanBeRecreated(agent: AgentKind) {
        #expect(SbxClient.cannotRecreate(agent, sandbox: "ws-\(agent.rawValue)") == nil)
    }

    @Test("A custom agent whose kit isn't registered can't be recreated, so its sandbox is kept")
    func unregisteredCustomAgentCannotBeRecreated() throws {
        let agent = AgentKind(rawValue: "sandshell-test-\(UUID().uuidString.lowercased())")

        let error = try #require(SbxClient.cannotRecreate(agent, sandbox: "ws-custom"))

        let message = try #require(error.errorDescription)
        #expect(message.contains("“ws-custom”"))
        #expect(message.contains("“\(agent.rawValue)”"))
        #expect(message.contains("Folder Settings ▸ Kits ▸ Custom Agents"), "Says where to register the kit")
    }
}

// MARK: - Launches first

/// The hold a session launch puts on a window's background sbx reads. One
/// process-wide table, so these run one at a time.
@Suite(.serialized)
struct SbxClientLaunchHoldTests {
    @Test("A launch holds background reads until it settles")
    func holdsUntilSettled() {
        let id = UUID()
        SbxClient.launchBegan(id)
        #expect(SbxClient.launchUnderway())
        SbxClient.launchSettled(id)
        #expect(!SbxClient.launchUnderway())
    }

    @Test("A launch that never settles stops holding after the limit")
    func expires() {
        let id = UUID()
        SbxClient.launchBegan(id)
        defer { SbxClient.launchSettled(id) }
        #expect(SbxClient.launchUnderway(now: .now.addingTimeInterval(SbxClient.launchHoldLimit - 1)))
        #expect(!SbxClient.launchUnderway(now: .now.addingTimeInterval(SbxClient.launchHoldLimit + 1)))
    }

    @Test("Beginning again restarts the hold")
    func restarts() async throws {
        let id = UUID()
        SbxClient.launchBegan(id)
        defer { SbxClient.launchSettled(id) }
        let first = Date.now
        try await Task.sleep(for: .milliseconds(50))
        SbxClient.launchBegan(id)
        #expect(SbxClient.launchUnderway(now: first.addingTimeInterval(SbxClient.launchHoldLimit + 0.01)))
    }

    @Test("One launch settling leaves the other's hold", .timeLimit(.minutes(1)))
    func eachLaunchHolds() async {
        let a = UUID(), b = UUID()
        SbxClient.launchBegan(a)
        SbxClient.launchBegan(b)
        SbxClient.launchSettled(a)
        #expect(SbxClient.launchUnderway())
        SbxClient.launchSettled(b)
        await SbxClient.afterLaunches()   // returns at once: nothing under way
        #expect(!SbxClient.launchUnderway())
    }
}

/// A rebuild brings a sandbox back with its kits (xmas-sandshell-udm6).
struct RebuildArgumentsTests {
    private let sandbox = Sandbox(name: "s", id: "1", agent: "shell", status: "running", workspaces: ["/w", "/x:ro"])

    @Test func noKitsIsTheAgentAndMounts() {
        #expect(SbxClient.recreateArguments(sandbox, kits: [], hub: nil)
                == ["create", "--no-progress", "--name", "s", "shell", "/w", "/x:ro"])
    }

    @Test func kitsComeBackBeforeTheAgent() {
        let args = SbxClient.recreateArguments(sandbox, kits: ["docker.io/sbx/github-ssh:latest"], hub: nil)
        #expect(args == ["create", "--no-progress", "--name", "s", "--kit", "docker.io/sbx/github-ssh:latest",
                         "shell", "/w", "/x:ro"])
    }

    @Test func theAgentsOwnKitIsntPassedAsAKit() {
        #expect(!SbxClient.recreateArguments(sandbox, kits: ["shell"], hub: nil).contains("--kit"))
    }

    @Test func theBergKitKeepsItsHub() throws {
        let hub = try #require(BergHub(hubURL: "https://hub.example.com"))
        let args = SbxClient.recreateArguments(sandbox, kits: ["berg"], hub: hub)
        #expect(args.contains("--kit-arg"))
    }
}

/// When Claude Code will stop at the folder-trust question.
struct ClaudeFolderTrustTests {
    private func config(_ trusted: [String: Bool]) -> Data {
        let projects = trusted.mapValues { ["hasTrustDialogAccepted": $0, "other": 1] as [String: Any] }
        return try! JSONSerialization.data(withJSONObject: ["projects": projects, "numStartups": 3])
    }

    @Test(arguments: [
        (["/w/app": true], "/w/app", true),
        (["/w/app": false], "/w/app", false),
        ([:], "/w/app", false),
        (["/w/other": true], "/w/app", false),
        (["/w": true], "/w/app/deep", true),
        (["/w/app": true], "/w/app/", true),
        (["/w/application": true], "/w/app", false),
    ] as [([String: Bool], String, Bool)])
    func readsTheRecord(trusted: [String: Bool], workdir: String, expected: Bool) {
        #expect(ClaudeFolderTrust.isTrusted(workdir: workdir, config: config(trusted)) == expected)
    }

    @Test func anUnreadableRecordSaysNothing() {
        #expect(ClaudeFolderTrust.isTrusted(workdir: "/w", config: Data("{not json".utf8)) == nil)
    }

    @Test func noProjectsAtAllIsNotTrusted() {
        #expect(ClaudeFolderTrust.isTrusted(workdir: "/w", config: Data("{}".utf8)) == false)
    }

    @Test func aYesIsAddedAndNothingElseChanges() throws {
        let before = config(["/w/other": false])
        let after = try #require(ClaudeFolderTrust.trusting("/w/app/", config: before))
        #expect(ClaudeFolderTrust.isTrusted(workdir: "/w/app", config: after) == true)
        #expect(ClaudeFolderTrust.isTrusted(workdir: "/w/other", config: after) == false)
        let root = try #require(JSONSerialization.jsonObject(with: after) as? [String: Any])
        #expect(root["numStartups"] as? Int == 3)
        #expect(((root["projects"] as? [String: Any])?["/w/other"] as? [String: Any])?["other"] as? Int == 1)
        #expect(ClaudeFolderTrust.trusting("/w", config: Data("{not json".utf8)) == nil, "Claude asks itself, then")
    }

    @Test func savingAYesKeepsTheFilesMode() throws {
        let folder = URL.temporaryDirectory.appending(path: "trust-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        let record = ClaudeFolderTrust.record(home: folder)
        try FileManager.default.createDirectory(at: record.deletingLastPathComponent(), withIntermediateDirectories: true)
        #expect(!ClaudeFolderTrust.trust("/w/app", record: record), "no record: none is made")
        try config([:]).write(to: record)
        let path = record.path(percentEncoded: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        #expect(ClaudeFolderTrust.trust("/w/app", record: record))
        #expect(ClaudeFolderTrust.isTrusted(workdir: "/w/app", record: record) == true)
        #expect(try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int == 0o600)
    }

    @Test func theMacsOwnRecordIsBesideItsFolder() {
        let home = URL(filePath: "/Users/me", directoryHint: .isDirectory)
        #expect(ClaudeFolderTrust.record(home: home).path == "/Users/me/.claude/.claude.json")
        #expect(ClaudeFolderTrust.record(home: home, macsOwn: true).path == "/Users/me/.claude.json")
    }

    @Test(arguments: [(#"{"hooks":{"Stop":[]}}"#, true), (#"{"hooks":{}}"#, false), (#"{"model":"opus"}"#, false)])
    func theQuestionMentionsHooks(settings: String, expected: Bool) throws {
        let folder = URL.temporaryDirectory.appending(path: "hooks-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder.appending(path: ".claude"), withIntermediateDirectories: true)
        try Data(settings.utf8).write(to: folder.appending(path: ".claude/settings.json"))
        let hooks = ClaudeFolderTrust.hasHooks(folder: folder)
        #expect(hooks == expected)
        let question = ClaudeFolderTrust.question(folder: "app", sandbox: "app-claude", hooks: hooks)
        #expect(question.detail.contains("hooks") == expected)
        #expect(question.detail.contains("app-claude") && question.detail.contains("isn’t about signing in"))
    }
}


// MARK: - MCP servers

/// `mcpServerNames(fromList:)` reads `sbx mcp ls`, which decides whether a new
/// sandbox gets the Mac's Xcode.
struct SbxClientMCPListTests {
    @Test("Reads the server names under the header", arguments: [
        ("NAME    TYPE    URL/COMMAND\nxcode   stdio   xcrun mcpbridge\ngithub  remote  https://api.example.com/mcp\n",
         Set(["xcode", "github"])),
        ("Starting sandbox daemon…\nNAME  TYPE  URL/COMMAND\nxcode stdio xcrun mcpbridge\n", Set(["xcode"])),
        ("NAME  TYPE  URL/COMMAND\n", Set<String>()),
        ("", Set<String>()),
    ])
    func readsNames(output: String, expected: Set<String>) {
        #expect(SbxClient.mcpServerNames(fromList: output) == expected)
    }

    @Test("Nothing before the header counts as a server")
    func ignoresBannerWithoutHeader() {
        #expect(SbxClient.mcpServerNames(fromList: "Starting sandbox daemon…\n").isEmpty)
    }
}
