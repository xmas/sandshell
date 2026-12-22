import Foundation

/// Builds the host-side command that launches a session's agent inside its
/// container via `sbx exec`. Ported from sbx.rs (`sbx_exec_command`,
/// `sandbox_shell_env`, `sandbox_path_setup_body`).
///
/// We emit a full `/bin/sh` script body. `TerminalSession` writes it to a temp
/// executable and points Ghostty's `command =` config at that single path —
/// sidestepping all config-file quoting concerns.
enum SbxCommand {
    private static let cargoHome = "/home/agent/.cargo"
    private static let cargoBin = "/home/agent/.cargo/bin"
    private static let rustupHome = "/home/agent/.rustup"

    /// Claude-only launch extras: `--model`/`--effort` overrides and Sandshell's status
    /// feed (`--settings` JSON naming the feed script, plus the env it reads).
    struct ClaudeOptions {
        var model: String?
        var effort: String?
        var statusScriptPath: String?
        var statusDir: String?
        var sessionID: String?
        /// Authenticate through sbx's credential proxy (see `proxyAuthSetup`).
        var sbxProxyAuth = false
    }

    /// Host locale forwarded into the container; `C.UTF-8` is universally present
    /// when the host doesn't export a UTF-8 `LANG`.
    private static var hostLang: String {
        let lang = ProcessInfo.processInfo.environment["LANG"] ?? ""
        return lang.uppercased().contains("UTF-8") ? lang : "C.UTF-8"
    }

    /// Base URL of the host's inference-gateway proxy as seen from the container
    /// (e.g. `http://host.docker.internal:3210`). Unset by default:
    /// `defaults write <bundle-id> inferenceGatewayURL http://host.docker.internal:3210`.
    private static var inferenceGatewayURL: String? {
        let v = UserDefaults.standard.string(forKey: "inferenceGatewayURL")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (v?.isEmpty ?? true) ? nil : v
    }

    /// In-container PATH setup, run ahead of the target program. Mirrors
    /// `sbx.rs::sandbox_path_setup_body`.
    /// Last on it: the commands Sandshell's kits give agents (`sandshell-notify`).
    private static var pathSetup: String {
        #"P="$PATH"; [ -d "\#(cargoBin)" ] && P="\#(cargoBin):$P"; [ -d "$HOME/bin" ] && P="$HOME/bin:$P"; [ -d "$HOME/.local/bin" ] && P="$HOME/.local/bin:$P"; [ -d \#(kitTools) ] && P="$P:\#(kitTools)"; export PATH="$P";"#
    }

    /// Where Sandshell's kits put the commands agents run (nothing else there).
    static let kitTools = "/opt/sandshell/tools"

    /// Claude Code plugins kits build in: beads' skill (the beads and berg
    /// kits). Given to Claude by path, because it reads the Mac's `~/.claude`
    /// (`CLAUDE_CONFIG_DIR`), not the sandbox's own, where sbx puts the skill
    /// (`agent-skill@1`) — as it does for every other agent, which finds it there.
    static let kitPlugins = ["/usr/share/beads/plugin"]

    /// A command line that runs `script` in a sandbox from a terminal, with a
    /// session's PATH and the Claude config its sessions use.
    static func inSandbox(_ name: String, home: String, sbxPath: String, run script: String) -> String {
        [shellQuote(sbxPath), "exec", "-it", shellQuote(name), "env", shellQuote("CLAUDE_CONFIG_DIR=\(home)/.claude"),
         "bash", "-c", shellQuote("\(pathSetup) \(script)")].joined(separator: " ")
    }

    /// `$KIT_PLUGINS`: `--plugin-dir` for Sandshell's own plugin and each of
    /// them this sandbox has.
    private static var kitPluginSetup: String {
        "KIT_PLUGINS=; " + ([ChatSession.sandshellPluginPath] + kitPlugins).map { #"[ -d \#($0) ] && KIT_PLUGINS="$KIT_PLUGINS --plugin-dir \#($0)";"# }.joined(separator: " ")
    }

    /// Claude auth via sbx's credential proxy. The sandbox's own
    /// `$HOME/.claude/.credentials.json` holds a placeholder token that sbx's
    /// proxy swaps for the real credential (refreshing OAuth on the host, once,
    /// for every sandbox). We keep `CLAUDE_CONFIG_DIR` on the mounted host
    /// `~/.claude` for settings/transcripts, so hand claude the placeholder via
    /// `CLAUDE_CODE_OAUTH_TOKEN` (which outranks the credentials file and is
    /// never refreshed) — otherwise every sandboxed claude refreshes the host
    /// file's token itself and they race (rotating refresh tokens).
    /// A token from the environment has only the scopes `CLAUDE_CODE_OAUTH_SCOPES`
    /// names (`user:inference` without it), and claude.ai's connectors need
    /// `user:mcp_servers`: so pass the scopes the same file lists, or Claude
    /// Code's usual set when it lists none.
    static var proxyAuthSetup: String {
        #"F="$HOME/.claude/.credentials.json"; T=$(sed -n 's/.*"accessToken":"\([^"]*\)".*/\1/p' "$F" 2>/dev/null); if [ -n "$T" ]; then export CLAUDE_CODE_OAUTH_TOKEN="$T"; S=$(sed -n 's/.*"scopes":\[\([^]]*\)\].*/\1/p' "$F" 2>/dev/null | tr -d '"' | tr ',' ' '); export CLAUDE_CODE_OAUTH_SCOPES="${S:-\#(defaultOAuthScopes)}"; fi;"#
    }

    /// The scopes Claude Code's own login asks for.
    static let defaultOAuthScopes = "user:inference user:profile user:sessions:claude_code user:mcp_servers user:file_upload"

    /// Whether to use `proxyAuthSetup`: requested, and not overridden by the
    /// opt-in inference gateway (which brings its own auth).
    private static func useProxyAuth(_ requested: Bool) -> Bool { requested && inferenceGatewayURL == nil }

    /// Tags on every session's in-container process (inherited by its children):
    /// `SANDSHELL_SESSION` (the sidebar session) and `SANDSHELL_LAUNCH` (this
    /// launch). `reapScript` kills by them, since processes in the sandbox
    /// outlive the host-side `sbx exec` (quit, crash, restart).
    struct ProcessTag {
        let session: UUID
        /// A held chat's agent keeps the tag of the launch that started it: a
        /// launch that reattaches takes that one (`ChatSession`).
        var launch = UUID()
        var pairs: [String] { ["SANDSHELL_SESSION=\(session.uuidString)", "SANDSHELL_LAUNCH=\(launch.uuidString)"] }
    }

    /// In the environment of a held chat's agent and its supervisor
    /// (`sandshell-hold` in Sandshell's kits): a reap of a session's leftovers
    /// before it launches spares them, so the launch can reattach.
    static let holdMarker = "SANDSHELL_HOLD=1"

    /// Where Sandshell's kits put the supervisor that keeps a chat's agent
    /// running while Sandshell is away.
    static let holdEntryPoint = "/opt/sandshell/bin/sandshell-hold"

    /// `sh -c` body run via `sbx exec <container>` that TERMs, then KILLs, every
    /// process whose environment carries `match` (e.g. `SANDSHELL_LAUNCH=<uuid>`).
    /// `immediate`: KILL at once, with no chance to write anything on the way
    /// out (a chat reloading a conversation another app is writing to).
    /// The graceful reap waits for stragglers only when its TERM reached
    /// something: most launches find nothing, and shouldn't wait a second for it.
    /// `sparing`: leave processes whose environment also carries this (`holdMarker`).
    static func reapScript(match: String, immediate: Bool = false, sparing: String? = nil) -> String {
        let spare = sparing == nil ? "" : #" && ! { tr '\0' '\n' < "$d/environ"; } 2>/dev/null | grep -qxF "$S""#
        func scan(_ signal: String, then: String = "") -> String {
            #"for d in /proc/[0-9]*; do { tr '\0' '\n' < "$d/environ"; } 2>/dev/null | grep -qxF "$M"\#(spare) && kill -\#(signal) "${d#/proc/}" 2>/dev/null\#(then); done"#
        }
        let vars = "M=\(shellQuote(match)); " + (sparing.map { "S=\(shellQuote($0)); " } ?? "")
        if immediate { return vars + scan("KILL") + "; true" }
        return vars + "f=; " + scan("TERM", then: " && f=1")
            + #"; [ -z "$f" ] || { sleep 1; "# + scan("KILL") + "; }; true"
    }

    /// Env pairs passed through `sbx exec ... env K=V ...`. Mirrors
    /// `sbx.rs::sandbox_shell_env`.
    /// `notifyDir`: where `sandshell-notify` leaves notifications (the
    /// workspace's `.sandshell/notify`, as the sandbox sees it).
    private static func envPairs(home: String, claude: ClaudeOptions?, tag: ProcessTag? = nil,
                                 notifyDir: String? = nil) -> [String] {
        // NOTE: we deliberately do NOT override HOME. The container's agents are
        // installed under its own home (/home/agent/.local/bin); forcing HOME to
        // the macOS host home made claude look for its install at
        // <hosthome>/.local/bin and warn "native installation … missing or
        // broken". We still point the agents at the **mounted host** config dirs
        // via CLAUDE_CONFIG_DIR/CODEX_HOME (absolute host paths), so credentials,
        // settings, and transcripts live in the user's real ~/.claude / ~/.codex.
        var pairs = [
            "COLORTERM=truecolor",
            "TERM=xterm-256color",
            // Forward the host locale so UTF-8 / box-drawing glyphs render (sbx-ui
            // pty.rs); fall back to a locale every container ships with.
            "LANG=\(hostLang)",
            "CARGO_HOME=\(cargoHome)",
            "RUSTUP_HOME=\(rustupHome)",
            "CLAUDE_CONFIG_DIR=\(home)/.claude",
        ]
        // `~/.codex` is only mounted when it exists on the host (MountPolicy
        // `.ifPresent`); otherwise keep sbx's own in-sandbox CODEX_HOME, which
        // carries its proxy-auth and MCP config, rather than point codex at an
        // unmounted path.
        if FileManager.default.fileExists(atPath: "\(home)/.codex") { pairs.append("CODEX_HOME=\(home)/.codex") }
        // Opt-in inference gateway: route claude through the host's
        // `inference-gateway-auth proxy`, which attaches the stored OAuth token.
        // The placeholder token only stops claude prompting for a login.
        if let gateway = inferenceGatewayURL {
            pairs += ["ANTHROPIC_BASE_URL=\(gateway)", "ANTHROPIC_AUTH_TOKEN=sandshell-inference-gateway"]
        }
        if let dir = claude?.statusDir, let sid = claude?.sessionID {
            pairs += ["SANDSHELL_STATUS_DIR=\(dir)", "SANDSHELL_SESSION_ID=\(sid)"]
        }
        if let tag { pairs += tag.pairs }
        if let notifyDir { pairs.append("SANDSHELL_NOTIFY_DIR=\(notifyDir)") }
        return pairs
    }

    /// In-container program for an agent kind (`shell` → an interactive bash).
    /// When `resumeID` is set for claude, resume that prior conversation.
    static func program(for agent: AgentKind, resumeID: String?, claude: ClaudeOptions?) -> String {
        switch agent {
        case .shell: return "bash"
        case .claude:
            var parts = ["claude"]
            if let id = resumeID { parts += ["--resume", shellQuote(id)] }
            if let model = claude?.model, !model.isEmpty { parts += ["--model", shellQuote(model)] }
            if let effort = claude?.effort, !effort.isEmpty { parts += ["--effort", shellQuote(effort)] }
            // Sandshell's status feed rides in as CLI settings (highest non-managed
            // precedence); the feed script chains to the user's own status line.
            if let script = claude?.statusScriptPath {
                parts += ["--settings", shellQuote(ClaudeStatusFeed.settingsJSON(scriptPath: script))]
            }
            return parts.joined(separator: " ")
        case .codex:
            // `codex resume <SESSION_ID>` continues a thread by UUID, skipping the
            // interactive picker. The id is the rollout's session_meta.id.
            if let id = resumeID { return "codex resume \(shellQuote(id))" }
            return "codex"
        default:
            // A kit agent runs its kit's entrypoint (`sbx exec` doesn't apply it).
            if !agent.isBuiltin, let entry = AgentProfileStore.profile(for: agent)?.entrypoint, !entry.isEmpty {
                return entry.map(shellQuote).joined(separator: " ")
            }
            return shellQuote(agent.rawValue)
        }
    }

    /// `/bin/sh` script body that launches `agent` in `containerName`, working
    /// in `workdir` (container-side path). Auto-starts the container if stopped.
    static func sessionScript(containerName: String,
                              workdir: String,
                              agent: AgentKind,
                              sbxPath: String,
                              home: String,
                              resumeID: String? = nil,
                              claude: ClaudeOptions? = nil,
                              tag: ProcessTag? = nil,
                              notifyDir: String? = nil) -> String {
        // `exec` so the sbx process replaces the shell, keeping signal semantics.
        return "#!/bin/sh\nexec " + launchCommand(
            containerName: containerName, workdir: workdir, agent: agent,
            sbxPath: sbxPath, home: home, resumeID: resumeID, claude: claude, tag: tag, notifyDir: notifyDir) + "\n"
    }

    /// The `sbx exec …` one-liner the session launches with — also shown in the
    /// Sandboxes inspector for copy/debug (mirrors sbx-ui's `sbx_exec_command`).
    static func launchCommand(containerName: String,
                              workdir: String,
                              agent: AgentKind,
                              sbxPath: String,
                              home: String,
                              resumeID: String? = nil,
                              claude: ClaudeOptions? = nil,
                              tag: ProcessTag? = nil,
                              notifyDir: String? = nil) -> String {
        // program(...) already returns a properly-quoted command line (incl. any
        // `--resume <id>`), so it's not re-quoted here.
        let auth = agent == .claude && useProxyAuth(claude?.sbxProxyAuth ?? false) ? " \(proxyAuthSetup)" : ""
        let program = program(for: agent, resumeID: resumeID, claude: claude)
        let bashc = agent == .claude ? "\(pathSetup)\(auth) \(kitPluginSetup) exec \(program) $KIT_PLUGINS"
            : "\(pathSetup)\(auth) exec \(program)"
        var parts: [String] = [shellQuote(sbxPath), "exec", "-it"]
        if !workdir.isEmpty { parts += ["-w", shellQuote(workdir)] }
        parts.append(shellQuote(containerName))
        parts += ["env", "-u", "MCP_GATEWAY_URL"]
        parts += envPairs(home: home, claude: claude, tag: tag, notifyDir: notifyDir).map(shellQuote)
        parts += ["bash", "-c", shellQuote(bashc)]
        return parts.joined(separator: " ")
    }

    /// Agents a native chat can run: each needs an ACP entry point inside its
    /// sandbox — Sandshell's kit (Claude, Codex) or native support (Gemini CLI).
    static let acpAgents: [AgentKind] = [.claude, .codex, .gemini]
    static func supportsACP(_ agent: AgentKind) -> Bool { acpAgents.contains(agent) }

    /// Where Sandshell's kits put the chat adapters: each kit's image overlay
    /// carries Node and the adapter, built in (the agents' images ship no Node).
    static let kitEntryPoints: [AgentKind: String] = [
        .claude: "/opt/sandshell/bin/sandshell-claude-acp",
        .codex: "/opt/sandshell/bin/sandshell-codex-acp",
    ]

    /// What the launch writes to stderr when it runs Sandshell's wrapper (the
    /// chat shows Undo and MCP), and once it's up.
    static let extrasMarker = "sandshell-extras: on"
    static let launchMarker = "sandshell-launch: up"

    /// The bundled copy of Sandshell's kits (`kits/` in the repo).
    static var bundledKits: URL? { Bundle.main.url(forResource: "kits", withExtension: nil) }

    /// How a chat's agent runs: under the kit's supervisor, which keeps it
    /// running while Sandshell is away (and reattaches to the one for
    /// `attach`, the conversation, if it's still running), or on its own.
    enum Hold: Equatable {
        case off
        case on(attach: String?)
    }

    /// Run a Sandshell kit's entry point, or say the sandbox lacks the kit.
    /// Held, through `sandshell-hold` where the sandbox's kit has it (one
    /// built before it runs the agent as before).
    private static func kitLaunch(_ agent: AgentKind, hold: Hold = .off) -> String {
        let entry = kitEntryPoints[agent]!
        var run = "exec \(entry)"
        if case .on(let attach) = hold {
            let id = attach.map { "--attach \(shellQuote($0)) " } ?? ""
            run = "[ -x \(holdEntryPoint) ] && exec \(holdEntryPoint) \(id)-- \(entry); " + run
        }
        return #"[ -x \#(entry) ] || { echo "sandshell: this sandbox doesn't have Sandshell's \#(agent.rawValue) kit (sandshell-\#(agent.rawValue)); rebuild it" >&2; exit 127; }; "#
            + (agent == .claude ? #"echo "\#(extrasMarker)" >&2; "# : "") + run
    }

    /// In-sandbox program (a `bash -c` body after PATH setup) that speaks ACP on
    /// stdio for `agent`, or nil when it has none.
    private static func acpProgram(for agent: AgentKind, sbxProxyAuth: Bool, hold: Hold) -> String? {
        switch agent {
        case .claude:
            // The kit's entry point runs the adapter through Sandshell's wrapper
            // (rewind, MCP status), driving the sandbox's own claude.
            let auth = useProxyAuth(sbxProxyAuth) ? proxyAuthSetup + " " : ""
            return auth + kitLaunch(.claude, hold: hold)
        case .codex:
            // `sbx run codex` writes a placeholder auth.json when it starts (sbx's
            // proxy swaps in the real credential); `sbx exec` doesn't, and without
            // it the adapter reports "Authentication required". Write the same one —
            // only into the sandbox's own ~/.codex, never a mounted host one.
            return #"H="$HOME/.codex"; "#
                + #"if [ "${CODEX_HOME:-$H}" = "$H" ] && [ ! -s "$H/auth.json" ] && [ -n "$SBX_CRED_OPENAI_MODE" ]; then "#
                + #"mkdir -p "$H" && printf '%s' '{"OPENAI_API_KEY":"proxy-managed"}' > "$H/auth.json"; fi; "#
                + kitLaunch(.codex, hold: hold)
        case .gemini:
            // Gemini CLI speaks ACP itself (`--acp`; `--experimental-acp` is the
            // deprecated spelling).
            return #"command -v gemini >/dev/null || { echo "sandshell: gemini isn't installed in this sandbox's image" >&2; exit 127; }; exec gemini --acp"#
        default:
            return nil
        }
    }

    /// `sbx` argv for a chat session: the agent's ACP entry point over plain
    /// stdio (`-i`, no TTY). Nil when the agent has no ACP support.
    /// `claudeModel`: the workspace's model for a Claude chat — the adapter
    /// starts on it (`ANTHROPIC_MODEL`) and lists it even when its own catalog
    /// lacks it (`ANTHROPIC_CUSTOM_MODEL_OPTION`), so chats run what terminals do.
    /// `hold`: whether the agent keeps running while Sandshell is away (the
    /// kit agents': Claude, Codex).
    static func acpArguments(agent: AgentKind = .claude, containerName: String, workdir: String,
                             home: String, sbxProxyAuth: Bool = false,
                             tag: ProcessTag? = nil, claudeModel: String? = nil, hold: Hold = .off,
                             notifyDir: String? = nil) -> [String]? {
        guard let program = acpProgram(for: agent, sbxProxyAuth: sbxProxyAuth, hold: hold) else { return nil }
        var args = ["exec", "-i"]
        if !workdir.isEmpty { args += ["-w", workdir] }
        args += [containerName, "env", "-u", "MCP_GATEWAY_URL"]
        args += envPairs(home: home, claude: nil, tag: tag, notifyDir: notifyDir)
        if agent == .claude, let model = claudeModel, !model.isEmpty {
            args += ["ANTHROPIC_MODEL=\(model)", "ANTHROPIC_CUSTOM_MODEL_OPTION=\(model)"]
        }
        // First thing it says: the exec got into the sandbox (see ChatSession).
        args += ["bash", "-c", #"echo "\#(launchMarker)" >&2; "# + pathSetup + " " + program]
        return args
    }

    /// `claude` options for one question answered from stdin and forgotten:
    /// Sonnet, no tools, no settings, hooks or MCP servers, no transcript.
    static func askOptions(_ instructions: String) -> [String] {
        ["-p", "--model", "sonnet", "--tools", "", "--no-session-persistence", "--setting-sources", "",
         "--strict-mcp-config", "--disable-slash-commands", "--system-prompt", instructions]
    }

    /// `sbx` argv that asks a sandbox's Claude (`askOptions`), signed in as its
    /// chats are. In /tmp, so nothing of the project's is read.
    static func askArguments(containerName: String, home: String, sbxProxyAuth: Bool, instructions: String) -> [String] {
        let auth = useProxyAuth(sbxProxyAuth) ? proxyAuthSetup + " " : ""
        return ["exec", "-i", "-w", "/tmp", containerName, "env", "-u", "MCP_GATEWAY_URL"]
            + envPairs(home: home, claude: nil)
            + ["bash", "-c", "\(pathSetup) \(auth)exec claude " + askOptions(instructions).map(shellQuote).joined(separator: " ")]
    }

    /// POSIX single-quote a token. Mirrors sbx.rs `shell_escape`.
    static func shellQuote(_ s: String) -> String {
        let safe = !s.isEmpty && s.unicodeScalars.allSatisfy { sc in
            let c = Character(sc)
            return c.isLetter || c.isNumber || "/._-:+@=,".contains(c)
        }
        if safe { return s }
        // Every U+0027 scalar, even one a combining mark joins to the next
        // (' + U+0301 is one Character): matching Characters, or Foundation's
        // non-literal search, skips it and leaves a quote open.
        return "'" + s.replacing(/'/.matchingSemantics(.unicodeScalar), with: "'\\''") + "'"
    }
}
