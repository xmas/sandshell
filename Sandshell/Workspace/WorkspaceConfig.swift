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
    /// nil = this Mac's. (On this Mac, each section has its own: `AgentPlace`.)
    var claudeAccount: String?
    /// Where new sessions start when nothing's picked (`AgentRunner`); nil =
    /// in its sandbox.
    var runner: AgentRunner?
    /// The sidebar's sections, in order; nil = only where new sessions start.
    var sections: [AgentPlace]?

    /// The section new sessions start in when nothing's picked.
    var defaultPlace: AgentPlace {
        let runner = runner ?? .sandbox
        return sections?.first { $0.runner == runner } ?? AgentPlace(runner: runner)
    }

    /// The folder's sections: the ones it has, and where new sessions start.
    var places: [AgentPlace] {
        let saved = sections ?? []
        return saved.contains(defaultPlace) ? saved : [defaultPlace] + saved
    }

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
        case declinedKitOffers, usesXcode, sections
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
        sections = (try? c.decodeIfPresent([AgentPlace].self, forKey: .sections)) ?? nil
        // Before sections, a folder that ran on this Mac had its chats'
        // account here: it's that section's now, not its sandbox's.
        if sections == nil, runner == .mac, let account = claudeAccount {
            sections = [AgentPlace(runner: .mac, account: account)]
            claudeAccount = nil
        }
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

/// An account as a section's heading says it: who, and — lighter, after it —
/// how, when it isn't a subscription ("API key").
struct AccountTitle: Hashable, Sendable {
    var name: String
    var note: String?
    /// False when nothing has said who's signed in (sbx's sign-in, before a chat tells).
    var isKnown = true
    var text: String { [name, note].compactMap(\.self).joined(separator: " ") }
}

/// Claude accounts a workspace's sandboxes can use instead of this Mac's
/// `~/.claude` — say a personal one on a work Mac whose own Claude is managed:
/// each a folder of its own (`~/.sandshell/claude-accounts/<name>/.claude`)
/// mounted into those sandboxes as Claude's config (`CLAUDE_CONFIG_DIR`), so
/// its sign-in, settings and transcripts stay there. The Mac's own Claude
/// never uses it. Only agents that run on the Mac can sign in to one: sbx
/// keeps one Claude sign-in for every sandbox (`sandboxNote`).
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

    /// Why a folder's own account doesn't sign in inside its sandbox, and what
    /// works. sbx's proxy puts its one Claude sign-in on every sandbox's
    /// requests; `/login` in any sandbox is caught by that proxy and becomes
    /// the sign-in of all of them (tested 2026-11-19, sbx 0.54). An API key
    /// scoped to the sandbox wins over it.
    static func sandboxNote(account: String, sandbox: String) -> String {
        "sbx keeps one Claude sign-in and uses it for every sandbox, so Claude in “\(sandbox)” runs as that account, not "
            + "“\(account)”. Don’t run /login there: it would change the account of all your sandboxes. To use “\(account)”, "
            + "add it on this Mac (Add Account, at the foot of the sidebar). Or give this sandbox an API key "
            + "from that account, billed as API use: sbx secret set anthropic --sandbox \(sandbox)"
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

    /// Where a sandbox's sign-in is remembered among those ("@" is in no
    /// account's name): the sandbox's own, and the one sbx uses for all of them.
    static func sandboxKey(_ sandbox: String) -> String { "@sandbox/\(sandbox)" }
    static let sharedSandboxKey = "@sandbox"

    /// The email `claude auth status` prints (its JSON: `"email"` while
    /// `"loggedIn"`); nil when it isn't signed in to an account with one.
    static func email(fromAuthStatus output: String) -> String? {
        guard let json = SbxClient.firstJSONObject(in: output), let data = json.data(using: .utf8),
              let status = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              status["loggedIn"] as? Bool != false,
              let email = status["email"] as? String, email.contains("@") else { return nil }
        return email
    }

    /// Who an account's folder says is signed in: the email Claude Code keeps
    /// in its `.claude.json` (beside `~/.claude`, or in a named account's).
    static func signedInEmail(_ account: String?, home: URL) -> String? {
        guard let data = try? Data(contentsOf: accountFile(account, home: home)),
              let saved = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let email = (saved["oauthAccount"] as? [String: Any])?["emailAddress"] as? String, !email.isEmpty else { return nil }
        return email
    }

    private static func accountFile(_ account: String?, home: URL) -> URL {
        account == nil ? home.appending(path: ".claude.json")
            : claudeHome(account, home: home).appending(path: ".claude/.claude.json")
    }

    /// `signedInEmail`, looked at again at most every half minute, and read
    /// only if it changed (the Mac's file can be megabytes, and the sidebar
    /// asks often). `afresh`: now.
    @MainActor static func email(_ account: String?, home: URL, afresh: Bool = false) -> String? {
        let key = claudeHome(account, home: home).path(percentEncoded: false)
        if !afresh, let kept = emails[key], Date.now.timeIntervalSince(kept.at) < 30 { return kept.email }
        let file = accountFile(account, home: home).path(percentEncoded: false)
        let changed = (try? FileManager.default.attributesOfItem(atPath: file))?[.modificationDate] as? Date
        if !afresh, let kept = emails[key], let changed, kept.changed == changed {
            emails[key]?.at = .now
            return kept.email
        }
        let email = signedInEmail(account, home: home)
        emails[key] = (.now, changed, email)
        return email
    }
    @MainActor private static var emails: [String: (at: Date, changed: Date?, email: String?)] = [:]

    /// Whether this Mac's organization decides who signs in to Claude on it
    /// (Claude Code's managed settings): another account may be refused, and
    /// that's for its administrator.
    static func isSignInManaged(
        settings: URL = URL(filePath: "/Library/Application Support/ClaudeCode/managed-settings.json")) -> Bool {
        guard let data = try? Data(contentsOf: settings),
              let saved = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
        return saved["forceLoginOrgUUID"] != nil || saved["forceLoginMethod"] != nil
    }

    /// What a section's heading and menus call its account. `email`: what its
    /// folder says (this Mac's accounts only).
    static func title(of place: AgentPlace, sandbox: String, email: String?) -> AccountTitle {
        if place.isMac {
            if let email { return AccountTitle(name: email) }
            let seen = seen(place.account)
            if let seen, seen.contains("@") { return AccountTitle(name: seen) }
            let name = place.account ?? "This Mac’s Claude"
            return seen?.hasPrefix("API key") == true ? AccountTitle(name: name, note: "API key") : AccountTitle(name: name)
        }
        let seen = seen(sandboxKey(sandbox)) ?? seen(sharedSandboxKey)
        if let seen, seen.contains("@") { return AccountTitle(name: seen) }
        if seen?.hasPrefix("API key") == true { return AccountTitle(name: sandbox, note: "API key") }
        // sbx's one Claude sign-in, which no chat has named yet.
        return AccountTitle(name: "Claude · sbx’s sign-in", isKnown: false)
    }

    /// Sign in without opening Claude Code itself, which first asks for a
    /// theme and whether to trust the folder; then say who's signed in. A
    /// Claude too old for `claude auth login` opens, for /login.
    /// (No single quotes: it's passed through a shell or two.)
    static let signInCommand = #"if claude auth --help 2>/dev/null | grep -q "Manage authentication"; then if claude auth login; then echo; claude auth status --text; echo; echo "Signed in. You can close this window."; else echo; echo "That did not sign you in. Close this window and try again."; fi; else echo "Type /login, finish in your browser, then /exit."; claude; fi"#

    /// A terminal on this Mac that signs `account` in (nil: this Mac's own),
    /// in the account's folder.
    static func signInScript(account: String?, home: URL) -> String {
        let q = SbxCommand.shellQuote
        var lines = ["#!/bin/bash", "cd \(q(home.path(percentEncoded: false))) 2>/dev/null || true"]
        if let account {
            lines.append("export CLAUDE_CONFIG_DIR=\(q(claudeHome(account, home: home).appending(path: ".claude").path(percentEncoded: false)))")
        }
        lines.append(intro("Signing Claude in for \(account.map { "“\($0)”" } ?? "this Mac’s own account"). Finish in your browser."))
        // Your login shell, for its PATH; bash in it, whatever shell that is.
        lines.append(#""${SHELL:-/bin/zsh}" -lc "# + q("bash -c " + q(signInCommand)))
        lines.append(waitToClose)
        return lines.joined(separator: "\n") + "\n"
    }

    /// A terminal that signs Claude in from inside `sandbox`: sbx's proxy opens
    /// the browser here and keeps the sign-in on this Mac, for every sandbox.
    static func signInScript(sandbox: String, home: URL, sbxPath: String = PathFixer.sbxPath()) -> String {
        let command = SbxCommand.inSandbox(sandbox, home: home.path(percentEncoded: false), sbxPath: sbxPath, run: signInCommand)
        return ["#!/bin/bash", intro("Signing Claude in for all your sandboxes. Finish in your browser."), command, waitToClose]
            .joined(separator: "\n") + "\n"
    }

    private static func intro(_ text: String) -> String { "printf '%s\\n\\n' \(SbxCommand.shellQuote(text))" }
    private static let waitToClose = #"printf '\nPress Return to close. '; read -r _"#

    /// Make `name`'s folder (and its `.claude`), ready to mount.
    static func make(_ name: String, home: URL) {
        try? FileManager.default.createDirectory(
            at: claudeHome(name, home: home).appending(path: ".claude", directoryHint: .isDirectory),
            withIntermediateDirectories: true)
    }
}
