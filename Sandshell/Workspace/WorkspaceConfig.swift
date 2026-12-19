import Foundation

/// Durable, workspace-scoped configuration persisted at
/// `<root>/.sandshell/config.json`: the mount policy, kits, primary agent,
/// and whether the user has confirmed the mount setup yet. Unlike `state.json`
/// (volatile, git-ignored) this is durable and tracked. See GA plan §5.
struct WorkspaceConfig: Codable {
    var schemaVersion: Int
    var policy: MountPolicy
    var primaryAgent: AgentKind
    /// Set once the user has reviewed/confirmed mounts in the mount-config UI.
    /// Drives whether that UI is shown on opening the workspace.
    var configured: Bool
    /// Auto-archive debounce/interval in seconds (consumed in Phase 7).
    var archiveInterval: TimeInterval
    /// Per-root appearance/terminal preferences. `nil` means this root has never
    /// customized its look and should inherit the global default (`ThemeDefaults`).
    var theme: ThemePreferences?
    /// Kit references applied to this workspace's sandboxes (`sbx create --kit`).
    var kits: [String]
    /// Which of Sandshell's own kits are on (`KitStore.sandshellKits`); nil =
    /// the registry's defaults. Kept apart from `kits` so an older Sandshell,
    /// which doesn't know them, never passes their bare names to sbx.
    var sandshellKits: [String]?
    /// Kits offered on a new sandbox (`KitStore.offeredOnCreate`) this folder
    /// said not to ask about again.
    var declinedKitOffers: [String]?
    /// Whether this folder's sandboxes get the Mac's Xcode
    /// (`SbxClient.xcodeMCPServer`); nil = not answered yet, so it's asked.
    var usesXcode: Bool?
    /// Which template tag sandboxes are created from (see `ImageChannel`).
    var imageChannel: ImageChannel
    /// `-t` reference when `imageChannel == .custom`.
    var customImage: String
    /// `claude --model` id for this workspace's Claude sessions; `nil` = Claude's default.
    var claudeModel: String?
    /// `claude --effort` level for this workspace's Claude sessions; `nil` = Claude's default.
    var claudeEffort: String?
    /// Custom (kit-defined) agents this workspace offers next to the builtins;
    /// their display identity lives app-globally in `AgentProfileStore`.
    var customAgents: [AgentKind] = []
    /// Agents work on a private clone of the repo inside the sandbox
    /// (`sbx create --clone`) instead of the folder itself; their commits come
    /// back through the `sandbox-<name>` git remote. nil = off.
    var cloneRepo: Bool?
    /// A Claude account of this workspace's own (`ClaudeAccounts`): its
    /// sandboxes' Claude uses that folder instead of this Mac's `~/.claude`.
    /// nil = this Mac's.
    var claudeAccount: String?
    /// Where its agents run (`AgentRunner`); nil = in its sandbox.
    var runner: AgentRunner?

    static let defaultArchiveInterval: TimeInterval = 1800   // 30 min

    init(policy: MountPolicy,
         primaryAgent: AgentKind = .claude,
         configured: Bool = false,
         archiveInterval: TimeInterval = WorkspaceConfig.defaultArchiveInterval,
         theme: ThemePreferences? = nil,
         kits: [String] = [],
         imageChannel: ImageChannel = .stable,
         customImage: String = "",
         claudeModel: String? = nil,
         claudeEffort: String? = nil,
         schemaVersion: Int = 1) {
        self.schemaVersion = schemaVersion
        self.policy = policy
        self.primaryAgent = primaryAgent
        self.configured = configured
        self.archiveInterval = archiveInterval
        self.theme = theme
        self.kits = kits
        self.imageChannel = imageChannel
        self.customImage = customImage
        self.claudeModel = claudeModel
        self.claudeEffort = claudeEffort
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion, policy, primaryAgent, configured, archiveInterval, theme, kits
        case imageChannel, customImage, claudeModel, claudeEffort, customAgents, sandshellKits, cloneRepo, claudeAccount, runner
        case declinedKitOffers, usesXcode
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Older configs' `mcpServers`/`mcpURL` (the sbx MCP gateway, since
        // removed) are left unread, and go at the next save.
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        policy = try c.decode(MountPolicy.self, forKey: .policy)
        primaryAgent = try c.decodeIfPresent(AgentKind.self, forKey: .primaryAgent) ?? .claude
        configured = try c.decodeIfPresent(Bool.self, forKey: .configured) ?? false
        archiveInterval = try c.decodeIfPresent(TimeInterval.self, forKey: .archiveInterval)
            ?? WorkspaceConfig.defaultArchiveInterval
        theme = try c.decodeIfPresent(ThemePreferences.self, forKey: .theme)
        // An official kit's v2 name becomes its v3 successor's.
        var current: [String] = []
        for kit in try c.decodeIfPresent([String].self, forKey: .kits) ?? [] where !current.contains(KitStore.current(kit)) {
            current.append(KitStore.current(kit))
        }
        kits = current
        imageChannel = try c.decodeIfPresent(ImageChannel.self, forKey: .imageChannel) ?? .stable
        customImage = try c.decodeIfPresent(String.self, forKey: .customImage) ?? ""
        claudeModel = try c.decodeIfPresent(String.self, forKey: .claudeModel)
        claudeEffort = try c.decodeIfPresent(String.self, forKey: .claudeEffort)
        customAgents = try c.decodeIfPresent([AgentKind].self, forKey: .customAgents) ?? []
        sandshellKits = try c.decodeIfPresent([String].self, forKey: .sandshellKits)
        declinedKitOffers = try c.decodeIfPresent([String].self, forKey: .declinedKitOffers)
        usesXcode = try c.decodeIfPresent(Bool.self, forKey: .usesXcode)
        cloneRepo = try c.decodeIfPresent(Bool.self, forKey: .cloneRepo)
        claudeAccount = try c.decodeIfPresent(String.self, forKey: .claudeAccount).flatMap { ClaudeAccounts.isValid($0) ? $0 : nil }
        // One a newer Sandshell knows and this one doesn't: its sandbox.
        runner = (try? c.decodeIfPresent(AgentRunner.self, forKey: .runner)) ?? nil
        // Builds before this field kept them in `kits`: move them over.
        let own = kits.filter(KitStore.isSandshellKit)
        if !own.isEmpty {
            kits.removeAll(where: KitStore.isSandshellKit)
            var moved = sandshellKits ?? []
            for kit in own where !moved.contains(kit) { moved.append(kit) }
            sandshellKits = moved
        }
    }

    // MARK: - Persistence

    static func url(root: URL) -> URL {
        WorkspaceState.controlDir(root: root).appending(path: "config.json")
    }

    /// Load persisted config, or `nil` if none exists yet.
    static func load(root: URL) throws -> WorkspaceConfig? {
        let url = url(root: root)
        DebugProfile.seedConfig(root: root, into: url)
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { return nil }
        return try JSONDecoder().decode(WorkspaceConfig.self, from: Data(contentsOf: url))
    }

    /// Where a folder's agents run, read from its config.json alone (none
    /// written yet, or unreadable: in its sandbox). For lists of folders: no
    /// debug-profile seeding, no report.
    static func peekRunner(root: URL) -> AgentRunner {
        guard let data = try? Data(contentsOf: url(root: root)),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let raw = dict["runner"] as? String else { return .sandbox }
        return AgentRunner(rawValue: raw) ?? .sandbox
    }

    /// Load the config or build a default one seeded from `home` — and, for a
    /// root that has never been configured, with the registry's default kits —
    /// also saying when config.json was there but couldn't be read. Pass that
    /// on (`WorkspaceStore.report`) for the window to say.
    static func loadReportingProblems(root: URL, home: URL) -> (config: WorkspaceConfig, unreadable: UnreadableWorkspaceFile?) {
        do {
            return (try load(root: root) ?? makeDefault(home: home), nil)
        } catch {
            return (makeDefault(home: home), setAside(root: root, error))
        }
    }

    /// config.json couldn't be read (a merge conflict, a typo): keep a copy
    /// before anything can save defaults over it, and say so.
    static func setAside(root: URL, _ error: any Error) -> UnreadableWorkspaceFile {
        .setAside(.config, file: url(root: root), error)
    }

    private static func makeDefault(home: URL) -> WorkspaceConfig {
        WorkspaceConfig(policy: .makeDefault(home: home), kits: KitStore.defaultRefs.filter { !KitStore.isSandshellKit($0) })
    }

    /// Atomically write to `<root>/.sandshell/config.json`.
    func save(root: URL) throws {
        try FileManager.default.createDirectory(
            at: WorkspaceState.controlDir(root: root), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: Self.url(root: root), options: .atomic)
    }
}

/// Claude accounts a workspace's sandboxes can use instead of this Mac's
/// `~/.claude` — say a personal one on a work Mac whose own Claude is managed:
/// each a folder of its own (`~/.sandshell/claude-accounts/<name>/.claude`)
/// mounted into those sandboxes as Claude's config (`CLAUDE_CONFIG_DIR`), so
/// its sign-in, settings and transcripts stay there. The Mac's own Claude
/// never uses it. Sign in once inside the sandbox (`/login`).
enum ClaudeAccounts {
    /// Where the accounts' folders are.
    static func root(home: URL) -> URL {
        home.appending(path: ".sandshell/claude-accounts", directoryHint: .isDirectory)
    }

    /// The folder standing for `$HOME` in Claude's paths (its `.claude` inside):
    /// `home` itself for this Mac's account.
    static func claudeHome(_ account: String?, home: URL) -> URL {
        account.map { root(home: home).appending(path: $0, directoryHint: .isDirectory) } ?? home
    }

    /// The accounts made so far, by name.
    static func names(home: URL) -> [String] {
        let dirs = (try? FileManager.default.contentsOfDirectory(atPath: root(home: home).path(percentEncoded: false))) ?? []
        return dirs.filter(isValid).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// A name that's a plain folder name: letters, digits, `.`, `_`, `-`; not hidden.
    static func isValid(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 40 && !name.hasPrefix(".")
            && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
    }

    /// What to say when sbx's global Anthropic credential would stand in for
    /// the account's own sign-in (its proxy overwrites the sign-in on every
    /// request to Anthropic; a credential scoped to the sandbox wins over it).
    /// The `anthropic` service holds an API key (`ANTHROPIC_API_KEY`): sbx has
    /// no sign-in with a Claude subscription scoped to one sandbox, so the
    /// subscription way is removing the global credential.
    static func overriddenWarning(account: String, sandbox: String) -> String {
        "This workspace uses its own Claude account (“\(account)”), but sbx holds an Anthropic credential for every "
            + "sandbox, and its proxy puts it on this sandbox's requests over the sign-in inside — so Claude here runs "
            + "as that credential's account, not “\(account)”. Either give this sandbox an API key of its own: on the "
            + "Mac run sbx secret set anthropic --sandbox \(sandbox) and paste an API key from “\(account)”'s Claude "
            + "Console (billed as API use, not its subscription). Or, to use its Claude subscription with /login, "
            + "remove the global credential: sbx secret rm anthropic — sandboxes that relied on it then need "
            + "another sign-in."
    }

    /// Who each account was last seen signed in as (a chat's `AgentAccount`),
    /// by name; "" is this Mac's. Shown beside it where accounts are picked.
    nonisolated(unsafe) static var seenDefaults: UserDefaults = .standard   // tests: a suite of their own
    private static let seenKey = "claudeAccountsSeen"

    static func remember(_ summary: String, for account: String?) {
        var seen = seenDefaults.dictionary(forKey: seenKey) as? [String: String] ?? [:]
        guard seen[account ?? ""] != summary else { return }
        seen[account ?? ""] = summary
        seenDefaults.set(seen, forKey: seenKey)
    }

    static func seen(_ account: String?) -> String? {
        (seenDefaults.dictionary(forKey: seenKey) as? [String: String])?[account ?? ""]
    }

    /// A terminal on this Mac that signs `account` in (nil: this Mac's own):
    /// Claude Code with the account's folder as its config, where /login goes.
    static func signInScript(account: String?, home: URL) -> String {
        let q = SbxCommand.shellQuote
        let name = account.map { "“\($0)”" } ?? "this Mac’s ~/.claude"
        var lines = ["#!/bin/bash", "cd \(q(home.path(percentEncoded: false))) 2>/dev/null || true"]
        if let account {
            lines.append("export CLAUDE_CONFIG_DIR=\(q(claudeHome(account, home: home).appending(path: ".claude").path(percentEncoded: false)))")
        }
        lines.append("printf '%s\\n\\n' \(q("Signing Claude in for \(name). Type /login, finish in your browser, then /exit."))")
        lines.append(#"exec "${SHELL:-/bin/zsh}" -lc claude"#)
        return lines.joined(separator: "\n") + "\n"
    }

    /// Make `name`'s folder (and its `.claude`), ready to mount.
    static func make(_ name: String, home: URL) {
        try? FileManager.default.createDirectory(
            at: claudeHome(name, home: home).appending(path: ".claude", directoryHint: .isDirectory),
            withIntermediateDirectories: true)
    }
}
