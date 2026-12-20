import Foundation

/// Where a workspace's agents run: in its sbx sandbox (the default), or as
/// plain processes on this Mac, with no sbx and no Docker (the Mac runner).
enum AgentRunner: String, Codable, Sendable, CaseIterable {
    case sandbox, mac

    /// The other one (⌥↩ in the Open palette).
    var other: AgentRunner { self == .mac ? .sandbox : .mac }

    /// What the sidebar, a chat's footer and its menus call it.
    var placeTitle: String { self == .mac ? "This Mac" : "Sandbox" }
    var symbolName: String { self == .mac ? "laptopcomputer" : "cube" }
}

/// One section of a folder's sidebar: a Claude account in one place.
struct AgentPlace: Codable, Hashable, Sendable {
    var runner: AgentRunner
    /// On this Mac, the Claude account's name (`ClaudeAccounts`; nil: the
    /// Mac's own `~/.claude`). A sandbox has none of its own here: its sign-in
    /// is sbx's, and its folder `WorkspaceConfig.claudeAccount`.
    var account: String?

    static let sandbox = AgentPlace(runner: .sandbox)
    static let mac = AgentPlace(runner: .mac)

    init(runner: AgentRunner, account: String? = nil) {
        self.runner = runner
        self.account = runner == .mac ? account : nil
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(runner: try c.decode(AgentRunner.self, forKey: .runner),
                  account: try c.decodeIfPresent(String.self, forKey: .account).flatMap { ClaudeAccounts.isValid($0) ? $0 : nil })
    }

    var isMac: Bool { runner == .mac }
}

/// A chat's ACP agent on this Mac: Sandshell's wrapper (the bundled
/// `kits/sandshell-claude/scripts/sandshell-acp.mjs`, the same file the kit
/// runs in a sandbox) on the Mac's Node, driving the adapter `MacAgentInstaller`
/// put under Application Support, in the chat's folder, as you.
enum MacAgent {
    /// What to run for a chat, and how.
    struct Launch: Equatable, Sendable {
        var executable: String
        var arguments: [String]
        var environment: [String: String]
        var directory: String
    }

    /// What a Mac-runner chat names as where it runs (in place of a sandbox's name).
    static let placeName = "this Mac"

    /// The agents that can run on the Mac so far.
    static func supports(_ agent: AgentKind) -> Bool { agent == .claude }

    /// The npm package and the kit whose `spec.yaml` pins its version.
    static func package(for agent: AgentKind) -> (name: String, kit: String)? {
        switch agent {
        case .claude: ("@agentclientprotocol/claude-agent-acp", "sandshell-claude")
        default: nil
        }
    }

    /// The adapter version a Sandshell kit pins (its `version` arg's default),
    /// so a chat runs the same adapter on the Mac as in a sandbox.
    static func pinnedVersion(spec: String) -> String? {
        guard let match = spec.firstMatch(of: /(?m)^\s+version:\s*\n\s+default:\s*"?([0-9]+\.[0-9]+\.[0-9]+)"?/) else { return nil }
        return String(match.1)
    }

    /// The bundled kit's folder (`Contents/Resources/kits/<kit>`).
    static func bundledKit(_ kit: String) -> URL? { SbxCommand.bundledKits?.appending(path: kit, directoryHint: .isDirectory) }

    /// Sandshell's Claude Code plugin (Canvas, notify, commands skills), as the
    /// kit carries it: loaded for the chat alone, as in a sandbox.
    static var claudePluginPath: String? {
        bundledKit("sandshell-claude")?.appending(path: "plugin").path(percentEncoded: false)
    }

    /// The commands agents run (`sandshell-browser`, `sandshell-notify`; a
    /// sandbox's are its kit's, `SbxCommand.kitTools`), for a session's PATH.
    static var toolsPath: String? {
        bundledKit("sandshell-claude")?.appending(path: "mac").path(percentEncoded: false)
    }

    /// The launch for `agent`'s chat in `workdir`. `base` is the environment to
    /// start from (this app's, with `PathFixer`'s PATH); `claude` the Mac's
    /// `claude`, which the adapter then drives (nil: the SDK's own copy);
    /// `claudeConfigDir` a workspace's own Claude account (nil: `~/.claude`);
    /// `tools` goes last on PATH (`toolsPath`).
    static func launch(agent: AgentKind, node: String, wrapper: String, adapterDir: String,
                                   claude: String?, workdir: String, model: String?,
                                   claudeConfigDir: String? = nil, tag: SbxCommand.ProcessTag? = nil,
                                   notifyDir: String? = nil, tools: String? = nil, base: [String: String]) -> Launch? {
        guard agent == .claude else { return nil }
        var env = base
        // Nothing of an sbx sandbox's, should Sandshell itself run in one.
        for key in ["MCP_GATEWAY_URL", "CLAUDE_CODE_OAUTH_TOKEN", "CLAUDECODE"] { env[key] = nil }
        // Nor what Xcode puts in a debug run's (an inserted dylib node can't load).
        for key in env.keys where key.hasPrefix("DYLD_") || key.hasPrefix("__XPC_DYLD_") { env[key] = nil }
        env["SANDSHELL_ACP_DIR"] = adapterDir
        if let claude { env["CLAUDE_CODE_EXECUTABLE"] = claude }
        if let claudeConfigDir { env["CLAUDE_CONFIG_DIR"] = claudeConfigDir }
        if let model, !model.isEmpty {
            env["ANTHROPIC_MODEL"] = model
            env["ANTHROPIC_CUSTOM_MODEL_OPTION"] = model
        }
        if let notifyDir { env["SANDSHELL_NOTIFY_DIR"] = notifyDir }
        for pair in tag?.pairs ?? [] {
            let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
            if kv.count == 2 { env[kv[0]] = kv[1] }
        }
        // The node it runs on comes first on PATH, for anything the adapter spawns.
        let nodeDir = (node as NSString).deletingLastPathComponent
        let path = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        if !path.split(separator: ":").contains(Substring(nodeDir)) { env["PATH"] = nodeDir + ":" + path }
        if let tools { env["PATH"] = (env["PATH"] ?? path) + ":" + tools }
        env["SANDSHELL_NODE"] = node
        return Launch(executable: node, arguments: [wrapper], environment: env, directory: workdir)
    }

    /// A terminal session's launch script on this Mac (Terminal mode on the
    /// Mac runner): the agent in your login shell, in its folder, as
    /// `SbxCommand.program` spells it (resume, model, effort, the status
    /// feed); `shell` is the login shell itself. Nil for a custom kit agent,
    /// which only its sandbox has. `plugin` is Sandshell's, for Claude
    /// (`claudePluginPath`); `tools` goes last on PATH (`toolsPath`), run by `node`.
    static func terminalScript(agent: AgentKind, workdir: String, resumeID: String? = nil,
                               claude: SbxCommand.ClaudeOptions? = nil, tag: SbxCommand.ProcessTag? = nil,
                               notifyDir: String? = nil, claudeConfigDir: String? = nil,
                               plugin: String? = nil, tools: String? = nil, node: String? = nil) -> String? {
        guard agent.isBuiltin else { return nil }
        let q = SbxCommand.shellQuote
        var env: [(String, String)] = []
        if let claudeConfigDir { env.append(("CLAUDE_CONFIG_DIR", claudeConfigDir)) }
        if let dir = claude?.statusDir, let sid = claude?.sessionID {
            env += [("SANDSHELL_STATUS_DIR", dir), ("SANDSHELL_SESSION_ID", sid)]
        }
        for pair in tag?.pairs ?? [] {
            let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
            if kv.count == 2 { env.append((kv[0], kv[1])) }
        }
        if let notifyDir { env.append(("SANDSHELL_NOTIFY_DIR", notifyDir)) }
        if let node { env.append(("SANDSHELL_NODE", node)) }
        let path = tools.map { #"export PATH="$PATH":"# + q($0) }
        var program = SbxCommand.program(for: agent, resumeID: resumeID, claude: claude)
        if agent == .claude, let plugin { program += " --plugin-dir " + q(plugin) }
        // An agent's PATH is added to after your profile has set its own.
        let run = agent == .shell
            ? (path.map { $0 + "\n" } ?? "") + #"exec "${SHELL:-/bin/zsh}" -l"#
            : #"exec "${SHELL:-/bin/zsh}" -lc "# + q((path.map { $0 + "; " } ?? "") + program)
        return (["#!/bin/sh",
                 // A debug run's inserted dylibs (Xcode's) aren't for the agent.
                 #"for v in $(env | sed -n 's/^\(DYLD_[A-Za-z_]*\)=.*/\1/p'); do unset "$v"; done"#,
                 "cd \(q(workdir)) || exit 1"]
                + env.map { "export \($0.0)=\(q($0.1))" }
                + [run]).joined(separator: "\n") + "\n"
    }

    /// The first executable called `name` on `path` (a PATH value).
    static func which(_ name: String, path: String?) -> String? {
        for dir in (path ?? "").split(separator: ":") where !dir.isEmpty {
            let candidate = "\(dir)/\(name)"
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    enum Problem: LocalizedError, Equatable {
        case unsupported(AgentKind)
        case noNode
        case notBundled
        case installFailed(String)

        var errorDescription: String? {
            switch self {
            case .unsupported(let agent):
                "\(agent.displayName) chats can’t run on this Mac yet: only Claude’s can. Start it in a "
                    + "sandbox, or start a Claude chat."
            case .noNode:
                "Running chats on this Mac needs Node.js, and Sandshell can’t find node on your PATH. Install it "
                    + "(brew install node, or nodejs.org), then Reconnect."
            case .notBundled:
                "This copy of Sandshell is missing its kits (Contents/Resources/kits), so it can’t run chats on this Mac."
            case .installFailed(let output):
                "Couldn’t install the Claude ACP adapter with npm:\n" + output
            }
        }
    }

    /// Everything needed to launch `agent` on this Mac: installs the adapter
    /// the first time (`onInstall` says so first).
    static func prepare(agent: AgentKind, workdir: String, model: String?, claudeConfigDir: String?,
                        tag: SbxCommand.ProcessTag?, notifyDir: String?,
                        onInstall: @escaping @MainActor @Sendable (String) -> Void = { _ in }) async throws -> Launch {
        guard supports(agent), let pkg = package(for: agent) else { throw Problem.unsupported(agent) }
        guard let kit = bundledKit(pkg.kit),
              let spec = try? String(contentsOf: kit.appending(path: "spec.yaml"), encoding: .utf8),
              let version = pinnedVersion(spec: spec) else { throw Problem.notBundled }
        let wrapper = kit.appending(path: "scripts/sandshell-acp.mjs").path(percentEncoded: false)
        guard FileManager.default.fileExists(atPath: wrapper) else { throw Problem.notBundled }
        let base = ProcessInfo.processInfo.environment
        guard let node = which("node", path: base["PATH"]) else { throw Problem.noNode }
        let adapterDir = try await MacAgentInstaller.shared.install(
            package: pkg.name, version: version, path: base["PATH"], onInstall: onInstall)
        let claude = which("claude", path: base["PATH"])
        guard let launch = launch(agent: agent, node: node, wrapper: wrapper, adapterDir: adapterDir.path(percentEncoded: false),
                                  claude: claude, workdir: workdir, model: model, claudeConfigDir: claudeConfigDir,
                                  tag: tag, notifyDir: notifyDir, tools: toolsPath, base: base)
        else { throw Problem.unsupported(agent) }
        return launch
    }
}

/// Installs the ACP adapters the Mac runner uses, once per version, with the
/// Mac's npm: `~/Library/Application Support/Sandshell/agents/<package>-<version>`.
/// Two chats starting at once share one install.
actor MacAgentInstaller {
    static let shared = MacAgentInstaller()

    private var installs: [String: Task<URL, Error>] = [:]

    /// Where adapters are installed.
    nonisolated static var root: URL {
        URL.applicationSupportDirectory.appending(path: "Sandshell/agents", directoryHint: .isDirectory)
    }

    /// The folder for `package@version` (its `node_modules` inside).
    static func folder(package: String, version: String, root: URL = root) -> URL {
        let name = package.split(separator: "/").last.map(String.init) ?? package
        return root.appending(path: "\(name)-\(version)", directoryHint: .isDirectory)
    }

    /// Whether `folder` holds a finished install of `package`.
    static func isInstalled(package: String, in folder: URL) -> Bool {
        FileManager.default.fileExists(atPath: folder.appending(path: "node_modules/\(package)/package.json").path(percentEncoded: false))
    }

    /// The installed adapter's folder, installing it first if need be.
    func install(package: String, version: String, path: String?,
                 onInstall: @escaping @MainActor @Sendable (String) -> Void) async throws -> URL {
        let folder = Self.folder(package: package, version: version)
        if Self.isInstalled(package: package, in: folder) { return folder }
        let key = folder.path(percentEncoded: false)
        if let running = installs[key] { return try await running.value }
        await onInstall("Installing \(package)@\(version) with npm (first time only)…")
        let task = Task { try await Self.runInstall(package: package, version: version, into: folder, path: path) }
        installs[key] = task
        defer { installs[key] = nil }
        return try await task.value
    }

    /// `npm install` into a scratch folder beside the real one, then moved
    /// into place, so a failed or interrupted install never looks finished.
    private static func runInstall(package: String, version: String, into folder: URL, path: String?) async throws -> URL {
        guard let npm = MacAgent.which("npm", path: path) else { throw MacAgent.Problem.noNode }
        let fm = FileManager.default
        try fm.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        let scratch = folder.deletingLastPathComponent().appending(path: ".install-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }
        let output = try await run(npm, ["install", "--silent", "--no-audit", "--no-fund",
                                         "--prefix", scratch.path(percentEncoded: false), "\(package)@\(version)"], path: path)
        guard output.status == 0, isInstalled(package: package, in: scratch) else {
            throw MacAgent.Problem.installFailed(String(output.text.suffix(2000)))
        }
        if fm.fileExists(atPath: folder.path(percentEncoded: false)) { try? fm.removeItem(at: folder) }
        try fm.moveItem(at: scratch, to: folder)
        Log.info(.sbx, "mac runner: installed \(package)@\(version) at \(folder.path(percentEncoded: false))")
        return folder
    }

    private static func run(_ executable: String, _ arguments: [String], path: String?) async throws -> (status: Int32, text: String) {
        let process = Process()
        process.executableURL = URL(filePath: executable)
        process.arguments = arguments
        var env = ProcessInfo.processInfo.environment
        if let path { env["PATH"] = path }
        process.environment = env
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        try process.run()
        // Read to the end off the caller's thread (npm's output can outgrow a pipe's buffer).
        return await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                cont.resume(returning: (process.terminationStatus, String(decoding: data.suffix(64 * 1024), as: UTF8.self)))
            }
        }
    }
}
