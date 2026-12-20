import Foundation
import Testing
@testable import Sandshell

/// The Mac runner: a chat's ACP adapter as a plain process on this Mac.
struct MacRunnerTests {
    // MARK: Pinned version

    @Test func pinnedVersionReadsTheVersionArgsDefault() {
        let spec = """
        schemaVersion: "3"
        args:
          version:
            default: "0.90.0"
            pattern: '^[0-9]+$'
            buildArg: ACP_VERSION
        """
        #expect(MacAgent.pinnedVersion(spec: spec) == "0.90.0")
    }

    @Test func pinnedVersionTakesAnUnquotedDefault() {
        #expect(MacAgent.pinnedVersion(spec: "args:\n  version:\n    default: 1.2.3\n") == "1.2.3")
    }

    @Test func pinnedVersionIsNilWithoutOne() {
        #expect(MacAgent.pinnedVersion(spec: "args:\n  hub:\n    default: \"x\"\n") == nil)
    }

    /// The bundled Claude kit pins a version, and has the wrapper and plugin the Mac launch runs.
    @Test func theBundledClaudeKitHasWhatTheMacLaunchNeeds() throws {
        let kit = try #require(MacAgent.bundledKit("sandshell-claude"))
        let spec = try String(contentsOf: kit.appending(path: "spec.yaml"), encoding: .utf8)
        #expect(MacAgent.pinnedVersion(spec: spec) != nil)
        #expect(FileManager.default.fileExists(atPath: kit.appending(path: "scripts/sandshell-acp.mjs").path(percentEncoded: false)))
        let plugin = try #require(MacAgent.claudePluginPath)
        #expect(FileManager.default.fileExists(atPath: plugin + "/.claude-plugin/plugin.json"))
    }

    // MARK: Launch

    private func launch(claude: String? = "/usr/local/bin/claude", model: String? = nil,
                        configDir: String? = nil, tag: SbxCommand.ProcessTag? = nil,
                        base: [String: String] = ["PATH": "/usr/bin:/bin", "HOME": "/Users/me"]) -> MacAgent.Launch? {
        MacAgent.launch(agent: .claude, node: "/opt/homebrew/bin/node", wrapper: "/App/kits/sandshell-acp.mjs",
                        adapterDir: "/Support/agents/claude-agent-acp-0.90.0", claude: claude,
                        workdir: "/Users/me/Code/app", model: model, claudeConfigDir: configDir,
                        tag: tag, notifyDir: "/Users/me/Code/app/.sandshell/notify", base: base)
    }

    @Test func runsTheWrapperOnNodeInTheChatsFolder() throws {
        let l = try #require(launch())
        #expect(l.executable == "/opt/homebrew/bin/node")
        #expect(l.arguments == ["/App/kits/sandshell-acp.mjs"])
        #expect(l.directory == "/Users/me/Code/app")
        #expect(l.environment["SANDSHELL_ACP_DIR"] == "/Support/agents/claude-agent-acp-0.90.0")
        #expect(l.environment["CLAUDE_CODE_EXECUTABLE"] == "/usr/local/bin/claude")
        #expect(l.environment["SANDSHELL_NOTIFY_DIR"] == "/Users/me/Code/app/.sandshell/notify")
        #expect(l.environment["HOME"] == "/Users/me")
    }

    @Test func nodesFolderComesFirstOnPathOnce() throws {
        #expect(try #require(launch()).environment["PATH"] == "/opt/homebrew/bin:/usr/bin:/bin")
        let already = try #require(launch(base: ["PATH": "/usr/bin:/opt/homebrew/bin"]))
        #expect(already.environment["PATH"] == "/usr/bin:/opt/homebrew/bin")
    }

    /// `sandshell-browser` and `sandshell-notify`, as a sandbox's chats have them.
    @Test func sandshellsCommandsComeLastOnPath() throws {
        let l = try #require(MacAgent.launch(agent: .claude, node: "/n/node", wrapper: "/w", adapterDir: "/a", claude: nil,
                                             workdir: "/", model: nil, tools: "/My App/mac", base: ["PATH": "/usr/bin"]))
        #expect(l.environment["PATH"] == "/n:/usr/bin:/My App/mac")
        #expect(l.environment["SANDSHELL_NODE"] == "/n/node")
    }

    @Test(arguments: ["sandshell-browser", "sandshell-notify"])
    func theBundledCommandsRunOnThisMac(name: String) throws {
        let tool = try #require(MacAgent.toolsPath) + "/" + name
        #expect(FileManager.default.isExecutableFile(atPath: tool))
        let script = try #require(MacAgent.bundledKit("sandshell-claude")).appending(path: "scripts/\(name).mjs")
        // In place of Node: say what it was given.
        let p = Process()
        p.executableURL = URL(filePath: tool)
        p.arguments = ["open", "a b"]
        p.environment = ["PATH": "/usr/bin:/bin", "SANDSHELL_NODE": "/bin/echo"]
        let out = Pipe()
        p.standardOutput = out
        try p.run()
        p.waitUntilExit()
        let said = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(said.hasSuffix("/mac/../scripts/\(name).mjs open a b\n"))
        #expect(FileManager.default.fileExists(atPath: script.path(percentEncoded: false)))
    }

    @Test func withoutTheMacsClaudeTheSDKsOwnRuns() throws {
        #expect(try #require(launch(claude: nil)).environment["CLAUDE_CODE_EXECUTABLE"] == nil)
    }

    @Test func modelAccountAndTagGoInTheEnvironment() throws {
        let tag = SbxCommand.ProcessTag(session: UUID())
        let l = try #require(launch(model: "claude-opus-5-5", configDir: "/Users/me/.sandshell/claude-accounts/home/.claude", tag: tag))
        #expect(l.environment["ANTHROPIC_MODEL"] == "claude-opus-5-5")
        #expect(l.environment["ANTHROPIC_CUSTOM_MODEL_OPTION"] == "claude-opus-5-5")
        #expect(l.environment["CLAUDE_CONFIG_DIR"] == "/Users/me/.sandshell/claude-accounts/home/.claude")
        #expect(l.environment["SANDSHELL_SESSION"] == tag.session.uuidString)
        #expect(l.environment["SANDSHELL_LAUNCH"] == tag.launch.uuidString)
    }

    @Test func noAccountLeavesClaudesOwnConfig() throws {
        #expect(try #require(launch()).environment["CLAUDE_CONFIG_DIR"] == nil)
    }

    /// Sandshell run inside an sbx sandbox mustn't hand its sandbox's plumbing to a Mac agent.
    @Test(arguments: ["MCP_GATEWAY_URL", "CLAUDE_CODE_OAUTH_TOKEN", "CLAUDECODE"])
    func sandboxPlumbingIsLeftOut(key: String) throws {
        let l = try #require(launch(base: ["PATH": "/usr/bin", key: "x"]))
        #expect(l.environment[key] == nil)
    }

    /// A debug run's inserted dylibs (Xcode's) would stop node loading.
    @Test(arguments: ["DYLD_INSERT_LIBRARIES", "DYLD_FRAMEWORK_PATH", "__XPC_DYLD_LIBRARY_PATH"])
    func dyldVariablesAreLeftOut(key: String) throws {
        let l = try #require(launch(base: ["PATH": "/usr/bin", key: "/x.dylib"]))
        #expect(l.environment[key] == nil)
    }

    @Test(arguments: [AgentKind.codex, .gemini, .shell])
    func onlyClaudeRunsOnTheMacSoFar(agent: AgentKind) {
        #expect(!MacAgent.supports(agent))
        #expect(MacAgent.launch(agent: agent, node: "/n", wrapper: "/w", adapterDir: "/a", claude: nil,
                                workdir: "/", model: nil, base: [:]) == nil)
    }

    // MARK: Terminal

    @Test func aMacTerminalRunsTheAgentInYourLoginShellInItsFolder() throws {
        let tag = SbxCommand.ProcessTag(session: UUID())
        let claude = SbxCommand.ClaudeOptions(model: "claude-opus-5-5", effort: "high", statusScriptPath: nil,
                                              statusDir: "/Users/me/app/.sandshell/status", sessionID: "S1")
        let script = try #require(MacAgent.terminalScript(agent: .claude, workdir: "/Users/me/My App", resumeID: "abc",
                                                          claude: claude, tag: tag, notifyDir: "/Users/me/My App/.sandshell/notify"))
        let lines = script.split(separator: "\n").map(String.init)
        #expect(lines.first == "#!/bin/sh")
        #expect(lines.contains("cd '/Users/me/My App' || exit 1"))
        #expect(lines.contains("export SANDSHELL_STATUS_DIR=/Users/me/app/.sandshell/status"))
        #expect(lines.contains("export SANDSHELL_SESSION_ID=S1"))
        #expect(lines.contains("export SANDSHELL_LAUNCH=\(tag.launch.uuidString)"))
        #expect(lines.contains("export SANDSHELL_NOTIFY_DIR='/Users/me/My App/.sandshell/notify'"))
        #expect(lines.last == #"exec "${SHELL:-/bin/zsh}" -lc 'claude --resume abc --model claude-opus-5-5 --effort high'"#)
        #expect(!script.contains("sbx"), "nothing of sbx's")
        #expect(!script.contains("CLAUDE_CONFIG_DIR"), "your own ~/.claude")
    }

    @Test func aMacTerminalHasSandshellsSkillsAndCommands() throws {
        func last(_ agent: AgentKind) throws -> String {
            let script = try #require(MacAgent.terminalScript(agent: agent, workdir: "/tmp/x", plugin: "/App/plugin",
                                                              tools: "/App/mac", node: "/n/node"))
            #expect(script.contains("export SANDSHELL_NODE=/n/node\n"))
            return try #require(script.split(separator: "\n").map(String.init).last)
        }
        #expect(try last(.claude) == #"exec "${SHELL:-/bin/zsh}" -lc 'export PATH="$PATH":/App/mac; claude --plugin-dir /App/plugin'"#)
        #expect(try last(.codex) == #"exec "${SHELL:-/bin/zsh}" -lc 'export PATH="$PATH":/App/mac; codex'"#, "the plugin is Claude's")
        let shell = try #require(MacAgent.terminalScript(agent: .shell, workdir: "/tmp/x", tools: "/App/mac"))
        #expect(shell.hasSuffix(#"export PATH="$PATH":/App/mac"# + "\n" + #"exec "${SHELL:-/bin/zsh}" -l"# + "\n"))
    }

    @Test func aMacShellIsYourLoginShell() throws {
        let script = try #require(MacAgent.terminalScript(agent: .shell, workdir: "/tmp/x"))
        #expect(script.hasSuffix(#"exec "${SHELL:-/bin/zsh}" -l"# + "\n"))
    }

    @Test func anAccountsTerminalUsesItsClaudeFolder() throws {
        let script = try #require(MacAgent.terminalScript(agent: .claude, workdir: "/tmp/x",
                                                          claudeConfigDir: "/Users/me/.sandshell/claude-accounts/home/.claude"))
        #expect(script.contains("export CLAUDE_CONFIG_DIR=/Users/me/.sandshell/claude-accounts/home/.claude\n"))
    }

    @Test func aKitAgentHasNoMacTerminal() {
        #expect(MacAgent.terminalScript(agent: AgentKind(rawValue: "berg-agent"), workdir: "/tmp/x") == nil)
    }

    /// The script really runs in /bin/sh: it gets to its folder and drops a debug run's dylib variables.
    @Test func theScriptRunsInSh() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "macrunner-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let folder = dir.path(percentEncoded: false)
        var script = try #require(MacAgent.terminalScript(agent: .shell, workdir: folder))
        // In place of the shell: say where it is and what's set.
        script = script.replacingOccurrences(of: #"exec "${SHELL:-/bin/zsh}" -l"#,
                                             with: #"pwd -P; echo "dyld=${DYLD_INSERT_LIBRARIES:-none}""#)
        let file = dir.appending(path: "launch.sh")
        try Data(script.utf8).write(to: file)
        let p = Process()
        p.executableURL = URL(filePath: "/bin/sh")
        p.arguments = [file.path(percentEncoded: false)]
        p.environment = ["PATH": "/usr/bin:/bin", "DYLD_INSERT_LIBRARIES": "/x.dylib"]
        let out = Pipe()
        p.standardOutput = out
        try p.run()
        p.waitUntilExit()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(text.contains(URL(filePath: folder).resolvingSymlinksInPath().path(percentEncoded: false).trimmingCharacters(in: CharacterSet(charactersIn: "/"))))
        #expect(text.contains("dyld=none"))
    }

    // MARK: which

    @Test func whichFindsTheFirstExecutableOnPath() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "macrunner-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appending(path: "a"), b = dir.appending(path: "b")
        for d in [a, b] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        // In a: not executable; in b: executable.
        FileManager.default.createFile(atPath: a.appending(path: "node").path(percentEncoded: false), contents: Data())
        let exe = b.appending(path: "node").path(percentEncoded: false)
        FileManager.default.createFile(atPath: exe, contents: Data(), attributes: [.posixPermissions: 0o755])
        let path = [a, b].map { $0.path(percentEncoded: false) }.joined(separator: ":")
        #expect(MacAgent.which("node", path: path) == exe)
        #expect(MacAgent.which("npm", path: path) == nil)
        #expect(MacAgent.which("node", path: nil) == nil)
    }

    // MARK: Installer

    @Test func installFolderIsNamedForThePackageAndVersion() {
        let root = URL(filePath: "/Support/agents", directoryHint: .isDirectory)
        let folder = MacAgentInstaller.folder(package: "@agentclientprotocol/claude-agent-acp", version: "0.90.0", root: root)
        #expect(folder.path(percentEncoded: false).hasSuffix("/Support/agents/claude-agent-acp-0.90.0/"))
    }

    @Test func anInstallCountsOnlyOnceItsPackageIsThere() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "macrunner-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let pkg = "@agentclientprotocol/claude-agent-acp"
        try FileManager.default.createDirectory(at: dir.appending(path: "node_modules/\(pkg)"), withIntermediateDirectories: true)
        #expect(!MacAgentInstaller.isInstalled(package: pkg, in: dir))
        FileManager.default.createFile(atPath: dir.appending(path: "node_modules/\(pkg)/package.json").path(percentEncoded: false),
                                       contents: Data("{}".utf8))
        #expect(MacAgentInstaller.isInstalled(package: pkg, in: dir))
    }

    // MARK: Config

    @Test func runnerRoundTripsInConfig() throws {
        var config = try JSONDecoder().decode(WorkspaceConfig.self, from: Data(#"{"policy":{"selections":[]}}"#.utf8))
        #expect(config.runner == nil)
        config.runner = .mac
        let again = try JSONDecoder().decode(WorkspaceConfig.self, from: JSONEncoder().encode(config))
        #expect(again.runner == .mac)
    }

    /// A runner a newer Sandshell wrote: this one runs the folder in its sandbox, and still reads the rest.
    @Test func anUnknownRunnerIsTheSandbox() throws {
        let config = try JSONDecoder().decode(WorkspaceConfig.self,
                                              from: Data(#"{"policy":{"selections":[]},"runner":"cloud","claudeModel":"m"}"#.utf8))
        #expect(config.runner == nil)
        #expect(config.claudeModel == "m")
    }

    // MARK: Chat

    @Test func aNewSandboxChatStartsInAuto() {
        #expect(ChatSession.startsInAuto(modes: ["default", "auto", "plan"], current: "default", onMac: false, taken: false))
    }

    /// Nothing fences a Mac chat in: it keeps the mode Claude starts in (Ask by default).
    @Test func aMacChatKeepsClaudesOwnMode() {
        #expect(!ChatSession.startsInAuto(modes: ["default", "auto", "plan"], current: "default", onMac: true, taken: false))
    }

    @Test(arguments: [(["default", "auto"], "default", true), (["default", "plan"], "default", false), (["default", "auto"], "auto", false)])
    func otherwiseItStaysAsItIs(modes: [String], current: String, taken: Bool) {
        #expect(!ChatSession.startsInAuto(modes: modes, current: current, onMac: false, taken: taken))
    }

    @MainActor @Test func yourFirstFewMacChatsSayWhereTheyRun() throws {
        let suite = "mac-intro-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        ChatSession.macIntroDefaults = defaults
        defer { ChatSession.macIntroDefaults = .standard; defaults.removePersistentDomain(forName: suite) }
        let shown = (0..<(ChatSession.macIntroLimit + 3)).map { _ in ChatSession.takeMacIntro() }
        #expect(shown == Array(repeating: true, count: ChatSession.macIntroLimit) + [false, false, false])
        let intro = ChatSession.macIntro(folder: NSHomeDirectory() + "/Code/app")
        #expect(intro.contains("~/Code/app") && intro.contains("asks before edits"))
    }

    @MainActor @Test func aMacChatLoadsTheBundledPlugin() throws {
        let meta = ChatSession.claudeSessionMeta(plugins: ["/App/kits/sandshell-claude/plugin"])
        let plugins = try #require(meta["claudeCode"]?["options"]?["plugins"])
        #expect(plugins == [["type": "local", "path": "/App/kits/sandshell-claude/plugin"]])
        let sandboxed = try #require(ChatSession.claudeSessionMeta["claudeCode"]?["options"]?["plugins"]?.array)
        #expect(sandboxed.map { $0["path"]?.string } == ["/opt/sandshell/plugin", "/usr/share/beads/plugin"],
                "in a sandbox: Sandshell's, and what its kits bring")
    }
}

/// A folder's sections: a Claude account in one place, all in one window. A
/// session remembers its section and can move to another.
@MainActor
final class FolderSectionsTests {
    private nonisolated let scratch = FileManager.default.temporaryDirectory
        .appending(path: "SandshellSectionsTests-\(UUID().uuidString)", directoryHint: .isDirectory).standardizedFileURL
    private nonisolated var root: URL { scratch.appending(path: "project", directoryHint: .isDirectory) }
    private nonisolated var home: URL { scratch.appending(path: "home", directoryHint: .isDirectory) }
    private var windows: [WorkspaceController] = []
    private let work = AgentPlace(runner: .mac, account: "work")

    private func prepare(opensIn runner: AgentRunner? = nil, sections: [AgentPlace]? = nil, sessions: [Session] = []) throws {
        for folder in [root, home] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        var config = WorkspaceConfig(policy: MountPolicy(), configured: true)
        config.runner = runner
        config.sections = sections
        try config.save(root: root)
        guard !sessions.isEmpty else { return }
        var state = try WorkspaceBootstrap.openOrCreate(root: root)
        state.sessions = sessions
        try state.save(root: root)
    }

    private func window() throws -> WorkspaceController {
        let controller = WorkspaceController(workspace: Workspace(rootURL: root, containerName: "project", policy: MountPolicy()),
                                             store: try WorkspaceStore.shared(root: root), home: home)
        windows.append(controller)
        return controller
    }

    private func old(_ name: String, agent: AgentKind = .claude) -> Session {
        Session(folderID: UUID(), agent: agent, name: name, order: 0, workdir: root.path, isChat: agent == .claude)
    }

    private func signIn(_ account: String?, as email: String) throws {
        let file = account == nil ? home.appending(path: ".claude.json")
            : ClaudeAccounts.claudeHome(account, home: home).appending(path: ".claude/.claude.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"oauthAccount":{"emailAddress":"\#(email)"}}"#.utf8).write(to: file)
    }

    deinit {
        let windows = windows, scratch = scratch
        Task { @MainActor in windows.forEach { $0.windowClosed() } }
        try? FileManager.default.removeItem(at: scratch)
    }

    @Test func aFolderStartsWithTheOneSectionItRunsIn() throws {
        try prepare()
        let w = try window()
        #expect(w.places == [.sandbox] && w.currentPlace == .sandbox && w.uses(.sandbox) && !w.uses(.mac))
    }

    @Test func everySectionsSessionsAreInTheOneWindow() throws {
        try prepare()
        let w = try window()
        w.addSection(.mac)
        let folder = try #require(w.folders.first).id
        let a = try #require(w.addSession(folderID: folder, agent: .claude, name: "A", chat: true, place: .sandbox))
        let b = try #require(w.addSession(folderID: folder, agent: .claude, name: "B", chat: true, place: .mac))
        #expect(w.sessions(in: .sandbox).map(\.id) == [a.id] && w.sessions(in: .mac).map(\.id) == [b.id])
        #expect(w.sessions(in: folder).count == 2 && Set(w.orderedSessions.map(\.id)) == [a.id, b.id])
        #expect(w.runsOnMac(b) && !w.runsOnMac(a))
        w.selection = .session(b.id)
        #expect(w.currentPlace == .mac, "a new session starts where the picked one is")
    }

    /// A chat on this Mac says nothing about the sandbox.
    @Test func aMacChatRunningIsntTheSandboxRunning() throws {
        try prepare()
        let w = try window()
        w.addSection(.mac)
        let folder = try #require(w.folders.first).id
        let b = try #require(w.addSession(folderID: folder, agent: .claude, name: "B", chat: true, place: .mac))
        w.setLive(b.id, true)
        #expect(w.containerPhases[.claude] != .running && w.liveSessionCount(inSandboxOf: .claude) == 0)
        let a = try #require(w.addSession(folderID: folder, agent: .claude, name: "A", chat: true, place: .sandbox))
        w.setLive(a.id, true)
        #expect(w.containerPhases[.claude] == .running && w.liveSessionCount(inSandboxOf: .claude) == 1)
    }

    /// The sandboxes' account is still theirs after the folder opens again.
    @Test func theSandboxesAccountStaysTheirs() throws {
        try prepare(opensIn: .mac)
        let w = try window()
        w.setClaudeAccount("work")
        let saved = try #require(try WorkspaceConfig.load(root: root))
        #expect(saved.claudeAccount == "work" && saved.places == [.mac])
    }

    /// Nobody asked for it to run outside the sandbox.
    @Test func aPastConversationNeverAddsAMacSection() throws {
        try prepare()
        let w = try window()
        w.setClaudeAccount("client")   // (so the sandbox's Claude doesn't look in the Mac's own)
        let file = TranscriptReader.claudeProjectFolder(for: root.path, home: home).appending(path: "\(UUID().uuidString).jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"type":"user","cwd":"\#(root.path)","message":{"role":"user","content":"Hello"}}"#.utf8).write(to: file)
        let record = try #require(ConversationRecord(url: file, date: .now, agent: .claude))
        let session = try #require(w.restoreSession(record, into: nil))
        #expect(w.places == [.sandbox] && session.place == .sandbox)
        #expect(w.session(id: session.id)?.transcriptPlace == .mac, "its first launch takes it along")
    }

    /// Work time needs no update of its own: a tick that changes nothing else publishes nothing.
    @Test func aWorkingChatPublishesOnlyWhatChanged() throws {
        try prepare()
        let w = try window()
        let folder = try #require(w.folders.first).id
        let a = try #require(w.addSession(folderID: folder, agent: .claude, name: "A", chat: true))
        let start = Date.now, wrote = start
        w.reportActivity(a.id, working: true, lastWrite: wrote, at: start)
        let before = w.runtime(a.id)
        let later = w.reportActivity(a.id, working: true, lastWrite: wrote, at: start.addingTimeInterval(5))
        #expect(w.runtime(a.id) == before && abs(later.workSeconds - 5) < 0.01)
    }

    @Test func aTasksOutputOnThisMacIsItsTail() async throws {
        try prepare()
        let file = scratch.appending(path: "output")
        try Data((String(repeating: "x", count: 50_000) + "the end").utf8).write(to: file)
        let tail = try #require(await WorkspaceController.tail(ofFile: file.path))
        #expect(tail.hasPrefix("…") && tail.hasSuffix("the end") && tail.count == 6001)
        #expect(await WorkspaceController.tail(ofFile: file.path + "-none") == nil)
    }

    /// "New Claude chat" hands out an unused one again, but never another section's.
    @Test func anUnusedChatIsReusedOnlyInItsOwnSection() throws {
        try prepare()
        let w = try window()
        let folder = try #require(w.folders.first).id
        let a = try #require(w.addSession(folderID: folder, agent: .claude, chat: true, place: .sandbox))
        #expect(w.addSession(folderID: folder, agent: .claude, chat: true, place: .mac)?.id != a.id)
        #expect(w.addSession(folderID: folder, agent: .claude, chat: true, place: .sandbox)?.id == a.id)
    }

    @Test(arguments: AgentRunner.allCases)
    func sessionsFromBeforeStayWhereTheFolderRan(_ runner: AgentRunner) throws {
        try prepare(opensIn: runner, sessions: [old("Old")])
        let w = try window()
        let here = AgentPlace(runner: runner)
        #expect(w.places == [here] && w.sessions(in: here).count == 1)
        // It's on disk at once, and changing where new ones start moves nothing.
        #expect(try WorkspaceBootstrap.openOrCreate(root: root).sessions.map(\.place) == [here])
        w.setOpensIn(runner.other)
        #expect(w.opensIn == runner.other && w.sessions(in: here).count == 1 && w.places.count == 2)
    }

    /// Two windows on a folder are the same sections.
    @Test func aSectionAddedInOneWindowIsInTheOther() throws {
        try prepare()
        let one = try window(), two = try window()
        one.addSection(.mac)
        #expect(two.places == [.sandbox, .mac])
    }

    @Test func aNamedAccountGetsAFolderAndItsOwnSection() throws {
        try prepare()
        let w = try window()
        w.addSection(work)
        #expect(w.places == [.sandbox, work])
        #expect(ClaudeAccounts.names(home: home) == ["work"])
        #expect(w.claudeHome(of: work) == ClaudeAccounts.claudeHome("work", home: home) && w.claudeHome(of: .mac) == home)
    }

    /// An account's sections stay together, whatever order they came in.
    @Test func anAccountsSandboxAndMacAreSideBySide() throws {
        try prepare(sections: [.mac, work])
        let suite = "SandshellSections-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        ClaudeAccounts.seenDefaults = defaults
        defer { ClaudeAccounts.seenDefaults = .standard; defaults.removePersistentDomain(forName: suite) }
        try signIn(nil, as: "you@home.example")
        try signIn("work", as: "you@work.example")
        let w = try window()
        ClaudeAccounts.remember("you@home.example", for: ClaudeAccounts.sandboxKey(w.containerName(for: .claude)))
        w.addSection(.sandbox)
        #expect(w.places.map { w.accountTitle($0).text } == ["you@home.example", "you@home.example", "you@work.example"])
    }

    @Test func movingASessionTakesItsConversationAlong() throws {
        try prepare()
        let w = try window()
        let folder = try #require(w.folders.first).id
        let chat = try #require(w.addSession(folderID: folder, agent: .claude, name: "Fix it", chat: true))
        w.setTranscriptID(chat.id, "conversation")
        w.move(chat.id, to: .mac)
        #expect(w.sessions(in: .mac).map(\.transcriptID) == ["conversation"])
        #expect(w.places == [.sandbox, .mac], "the one it left stays till it's removed")
        #expect(w.session(id: chat.id)?.transcriptPlace == nil, "both keep it in this Mac's ~/.claude")
    }

    /// Another account's folder is elsewhere: the next launch brings it along.
    @Test func movingToAnotherAccountRemembersWhereTheConversationIs() throws {
        try prepare(opensIn: .mac, sections: [.mac, work])
        let w = try window()
        let folder = try #require(w.folders.first).id
        let chat = try #require(w.addSession(folderID: folder, agent: .claude, name: "Fix it", chat: true))
        w.move(chat.id, to: work)
        var moved = try #require(w.session(id: chat.id))
        #expect(w.place(of: moved) == work && w.conversationHome(of: moved) == home)
        w.move(chat.id, to: .mac)
        moved = try #require(w.session(id: chat.id))
        #expect(moved.transcriptPlace == nil && w.conversationHome(of: moved) == home, "back before it launched there")
    }

    @Test func aSessionMovesOnlyWhereItCanRun() throws {
        try prepare(sections: [.sandbox, .mac, work])
        let w = try window()
        var codex = old("Codex", agent: .codex)
        #expect(Set(w.moveTargets(old("Claude"))) == [.mac, work])
        #expect(!w.moveTargets(codex).contains(.sandbox) && w.moveTargets(codex).contains(.mac), "a Codex terminal runs on the Mac")
        codex.isChat = true
        #expect(w.moveTargets(codex).isEmpty, "its chat doesn't yet")
        codex.isChat = false
        codex.place = .mac
        #expect(w.moveTargets(codex) == [.sandbox], "Claude accounts are nothing to it")
        w.move(UUID(), to: .mac)   // not one of its sessions: nothing happens
    }

    @Test func aFolderWithOneSectionStillOffersTheOtherPlace() throws {
        try prepare()
        let w = try window()
        #expect(w.moveTargets(old("Claude")) == [.mac])
    }

    @Test func removingASectionClosesItsSessionsAndNoOthers() throws {
        try prepare()
        let w = try window()
        let folder = try #require(w.folders.first).id
        let kept = try #require(w.addSession(folderID: folder, agent: .claude, name: "Kept", chat: true, place: .sandbox))
        _ = w.addSession(folderID: folder, agent: .claude, name: "Gone", chat: true, place: .mac)
        w.removeSection(.mac)
        #expect(w.places == [.sandbox] && w.orderedSessions.map(\.id) == [kept.id])
        w.removeSection(.sandbox)
        #expect(w.places == [.sandbox] && w.orderedSessions.count == 1, "the last one stays")
    }

    @Test func removingWhereNewSessionsStartMovesThatOn() throws {
        try prepare(opensIn: .mac, sections: [.mac, .sandbox])
        let w = try window()
        w.removeSection(.mac)
        #expect(w.places == [.sandbox] && w.opensIn == .sandbox)
        let saved = try #require(try WorkspaceConfig.load(root: root))
        #expect(saved.places == [.sandbox], "and it's saved")
    }

    @Test func aMacFoldersAccountBecomesItsSection() throws {
        let json = #"{"policy":{"selections":[]},"runner":"mac","claudeAccount":"work"}"#
        let config = try JSONDecoder().decode(WorkspaceConfig.self, from: Data(json.utf8))
        #expect(config.places == [work] && config.defaultPlace == work && config.claudeAccount == nil)
        let sandboxed = try JSONDecoder().decode(WorkspaceConfig.self, from: Data(#"{"policy":{"selections":[]},"claudeAccount":"work"}"#.utf8))
        #expect(sandboxed.places == [.sandbox] && sandboxed.claudeAccount == "work", "the sandbox's stays its own")
    }

    /// An empty chat says what it can reach where it really runs.
    @Test func anEmptyChatSaysWhereItWorks() {
        func model(_ place: String) -> ChatEmptyModel { ChatEmptyModel(agent: "Claude", sandbox: place, folder: "/r", showsTips: false) }
        let mac = model(MacAgent.placeName), sandbox = model("project")
        #expect(mac.about.contains("on this Mac") && !mac.about.contains("sandbox"))
        #expect(!mac.facts.contains { ($0.title + $0.detail).localizedCaseInsensitiveContains("shared") })
        #expect(mac.facts.contains { $0.title == "This Mac" && $0.symbol == "laptopcomputer" })
        #expect(sandbox.about.contains("in its sandbox") && sandbox.facts.contains { $0.title == "project" })
    }

    @Test func aForkStaysWhereItsSourceRuns() {
        var source = old("Source")
        source.place = work
        #expect(Session.fork(of: source, name: "Fork", order: 1, workdir: "/tmp", at: .now).place == work)
    }

    @Test(arguments: [
        (AgentRunner.sandbox, AgentRunner.mac, "you@work.example", false, false, ["anything you can", "Claude there is you@work.example."], ["stops", "moves to that account"]),
        (.sandbox, .mac, "you@work.example", true, true, ["This conversation moves to that account", "What it’s doing now stops."], []),
        (.mac, .sandbox, nil, false, false, ["only reach the folders you shared"], ["Claude there", "stops"]),
        (.mac, .mac, "you@work.example", true, false, ["This conversation moves to that account"], ["anything you can", "only reach"]),
    ] as [(AgentRunner, AgentRunner, String?, Bool, Bool, [String], [String])])
    func movingSaysWhatChanges(from: AgentRunner, to: AgentRunner, account: String?, changes: Bool, working: Bool, says: [String], not: [String]) {
        let asked = MainWindowController.moveQuestion("Fix it", from: from, to: to, account: account, changesAccount: changes, working: working)
        #expect(asked.info.contains("with its history"))
        for text in says { #expect(asked.info.contains(text)) }
        for text in not { #expect(!asked.info.contains(text)) }
        #expect(asked.button == (from == to ? "Continue" : to == .mac ? "Continue on This Mac" : "Continue in Sandbox"))
    }

    @Test func removingSaysHowManySessionsCloseAndWhatStays() {
        let one = MainWindowController.removeQuestion("you@home.example", place: .mac, sessions: 1)
        #expect(one.title == "Remove “you@home.example · This Mac” from this folder?" && one.info.hasPrefix("Its session closes."))
        let more = MainWindowController.removeQuestion("client API key", place: .sandbox, sessions: 3)
        #expect(more.info.hasPrefix("Its 3 sessions close.") && more.info.contains("The sandbox stays") && more.info.contains("Search Sessions"))
        let work = MainWindowController.removeQuestion("you@work.example", place: AgentPlace(runner: .mac, account: "work"), sessions: 1)
        #expect(!work.info.contains("Search Sessions"), "search doesn't look there")
    }
}

/// What the Add Section dialog offers, and what it won't yet.
struct AddSectionChoicesTests {
    private let shared = AccountTitle(name: "you@home.example"), other = AccountTitle(name: "you@work.example")
    private let work = AgentPlace(runner: .mac, account: "work")

    private func choices(taken: Set<AgentPlace> = [.sandbox], macOnly: Bool = false) -> AddSectionChoices {
        AddSectionChoices(known: [(.sandbox, shared, true), (.mac, shared, true), (work, other, false)],
                          taken: taken, names: ["work"], macOnly: macOnly)
    }

    @Test func theSameAccountInBothPlacesIsOneChoice() {
        let c = choices()
        #expect(c.accounts.map(\.title.name) == ["you@home.example", "you@work.example", "Another subscription…"])
        #expect(c.accounts[0].places == [.sandbox: .sandbox, .mac: .mac])
    }

    @Test func whatsASectionAlreadyIsntOfferedAgain() {
        let c = choices()
        #expect(c.place(.known(shared), in: .sandbox) == nil && c.refusal(.known(shared), in: .sandbox) == "Already in this folder.")
        #expect(c.place(.known(shared), in: .mac) == .mac && !c.isUsedUp(.known(shared)))
        #expect(c.runner(for: .known(shared), keeping: .sandbox) == .mac, "the place that's left is picked")
        let full = choices(taken: [.sandbox, .mac])
        #expect(full.isUsedUp(.known(shared)) && full.first == .known(other))
        #expect(choices(taken: [.sandbox, .mac, work]).first == .new)
    }

    /// sbx has one sign-in for every sandbox: another account is only for this Mac.
    @Test func anotherAccountCantRunInASandboxYet() {
        let c = choices()
        for id in [AddSectionChoices.ID.known(other), .new] {
            #expect(c.place(id, in: .sandbox, name: "client") == nil)
            #expect(c.refusal(id, in: .sandbox)?.contains("share one Claude sign-in") == true)
            #expect(c.refusal(id, in: .mac) == nil)
        }
    }

    @Test func aNewAccountNeedsANameOfItsOwn() {
        let c = choices()
        #expect(c.place(.new, in: .mac, name: "client") == AgentPlace(runner: .mac, account: "client"))
        for name in ["", "Work", "a b", ".hidden"] { #expect(c.place(.new, in: .mac, name: name) == nil) }
        #expect(c.nameProblem("") == nil, "nothing typed yet isn't a mistake")
        #expect(c.nameProblem("Work")?.contains("with that name") == true)
    }

    @Test func theChatsWindowOffersOnlyThisMac() {
        let c = choices(taken: [.mac], macOnly: true)
        #expect(c.accounts.allSatisfy { $0.places[.sandbox] == nil })
        #expect(c.isUsedUp(.known(shared)) && c.first == .known(other))
    }

    @Test(arguments: [(#"{"forceLoginOrgUUID":"x"}"#, true), (#"{"forceLoginMethod":"claudeai"}"#, true), (#"{"model":"opus"}"#, false), ("", false)])
    func aManagedMacIsKnownByItsSettings(_ json: String, managed: Bool) throws {
        let file = URL.temporaryDirectory.appending(path: "managed-\(UUID().uuidString).json")
        try Data(json.utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(ClaudeAccounts.isSignInManaged(settings: file) == managed)
    }
}
