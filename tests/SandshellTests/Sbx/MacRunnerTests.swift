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
        let meta = ChatSession.claudeSessionMeta(pluginPath: "/App/kits/sandshell-claude/plugin")
        let plugins = try #require(meta["claudeCode"]?["options"]?["plugins"])
        #expect(plugins == [["type": "local", "path": "/App/kits/sandshell-claude/plugin"]])
        #expect(ChatSession.claudeSessionMeta == ChatSession.claudeSessionMeta(pluginPath: ChatSession.sandshellPluginPath))
    }
}
