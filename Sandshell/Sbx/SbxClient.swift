import Foundation
import Synchronization

/// Thin async wrapper around the `sbx` CLI. Each call shells out via `Process`.
/// Ports the invocations proven in the Tauri app's `sbx.rs`.
actor SbxClient {
    static let shared = SbxClient()

    /// Looked up each time: the Welcome can install sbx while the app is open.
    private var sbx: String { PathFixer.sbxPath() }
    /// `hasServiceSecret` result per service + scope, briefly cached (checked per launch).
    private var secretCache: [String: (Bool, Date)] = [:]
    /// Whether the log says yet if sbx's exec inspection includes what an exec runs.
    private var loggedExecCommands = false
    /// Reads under way that another caller asking the same can share (`sbx ls`,
    /// `sbx secret ls`), each with the `changes` count it started at.
    private var sharedReads: [[String]: (task: Task<CommandOutput, Error>, changes: Int)] = [:]
    /// Commands that may change what those reads say, counted as each starts
    /// and ends: a read begun before one of them isn't shared after it.
    private var changes = 0
    /// Source kits build one at a time (sbx's builder can't take two).
    let kitBuilds = KitBuildQueue()

    // MARK: - Listing

    /// What `sbx diagnose` found, as JSON; nil if it said nothing. It fails when
    /// a check does, so its exit status isn't asked. (`SbxSetup.isSignedIn`)
    func diagnosis() async -> String? {
        guard let out = try? await run(["--no-input", "diagnose", "--json"], routine: true, timeout: 20) else { return nil }
        return out.stdout.isEmpty ? nil : out.stdout
    }

    /// A sandbox's network policy in brief: hosts allowed and denied
    /// (`sbx policy ls <name> --json`); nil if sbx can't say.
    func networkPolicy(sandbox: String) async -> (allowed: Int, denied: Int)? {
        guard let out = try? await run(["policy", "ls", sandbox, "--json"], routine: true, timeout: 15), out.ok,
              let data = out.stdout.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rules = json["rules"] as? [[String: Any]] else { return nil }
        var allowed = Set<String>(), denied = Set<String>()
        for rule in rules where rule["resource_type"] as? String == "network" && (rule["status"] as? String ?? "active") == "active" {
            let hosts = rule["resources"] as? [String] ?? []
            if rule["decision"] as? String == "deny" { denied.formUnion(hosts) } else { allowed.formUnion(hosts) }
        }
        return (allowed.count, denied.count)
    }

    // MARK: - Network requests

    /// Every sandbox's pending network approvals (`sbx policy approval ls
    /// --json`); nil when sbx can't say (one without approvals, no daemon).
    /// Asked every few seconds: routine, and an older sbx's refusal is said once.
    func networkRequests() async -> [NetworkRequest]? {
        guard let out = try? await run(["policy", "approval", "ls", "--json"], routine: true, timeout: 15) else { return nil }
        guard out.ok, let found = NetworkRequest.parse(out.stdout) else {
            if !loggedApprovalFailure {
                loggedApprovalFailure = true
                Log.info(.sbx, "can't list network approvals (exit \(out.status)): \(out.stderr.isEmpty ? out.stdout.prefix(300) : out.stderr.prefix(300))")
            }
            return nil
        }
        loggedApprovalFailure = false
        return found
    }
    private var loggedApprovalFailure = false

    /// Every network rule on this Mac (`sbx policy ls --json`); nil when sbx can't say.
    func networkRules() async -> [NetworkRule]? {
        guard let out = try? await run(["policy", "ls", "--json"], routine: true, timeout: 20), out.ok else { return nil }
        return NetworkRule.parse(out.stdout)
    }

    /// How often each sandbox has called each host (`sbx policy log --json`).
    func networkCalls() async -> [NetworkCalls.Entry]? {
        guard let out = try? await run(["policy", "log", "--json"], routine: true, timeout: 20), out.ok else { return nil }
        return NetworkCalls.parse(out.stdout)
    }

    /// Add a rule, or take one away (`sbx policy rm network --resource …`).
    func applyNetworkRule(_ step: NetworkRuleStep) async throws {
        switch step {
        case .allow(let host, let sandbox): try await allowNetwork(host, sandbox: sandbox)
        case .block(let host, let sandbox): try await denyNetwork(host, sandbox: sandbox)
        case .remove(let rule):
            let out = try await run(["--no-input", "policy", "rm", "network"] + (rule.sandbox.map { ["--sandbox", $0] } ?? [])
                                    + ["--resource", rule.resource, "--force"], timeout: 30)
            if !out.ok { throw SbxError.command(out.stderr.isEmpty ? out.stdout : out.stderr) }
        }
    }

    /// `sbx policy approval respond <id> --option <option>`.
    func respondToNetworkRequest(_ id: String, option: String) async throws {
        let out = try await run(["--no-input", "policy", "approval", "respond", id, "--option", option], timeout: 30)
        if !out.ok { throw SbxError.command(out.stderr.isEmpty ? out.stdout : out.stderr) }
    }

    /// `sbx policy allow network [--sandbox <name>] <resources>`: every
    /// sandbox's, or one's.
    func allowNetwork(_ resources: String, sandbox: String?) async throws {
        let out = try await run(["--no-input", "policy", "allow", "network"] + (sandbox.map { ["--sandbox", $0] } ?? []) + [resources],
                                timeout: 30)
        if !out.ok { throw SbxError.command(out.stderr.isEmpty ? out.stdout : out.stderr) }
    }

    /// `sbx policy deny network [--sandbox <name>] <resources>`.
    func denyNetwork(_ resources: String, sandbox: String?) async throws {
        let out = try await run(["--no-input", "policy", "deny", "network"] + (sandbox.map { ["--sandbox", $0] } ?? []) + [resources],
                                timeout: 30)
        if !out.ok { throw SbxError.command(out.stderr.isEmpty ? out.stdout : out.stderr) }
    }

    /// Take back `allowNetwork` for one sandbox; whether the rule is gone
    /// (with its sandbox, or by hand, counts).
    func endNetworkAllowance(_ destination: String, sandbox: String) async -> Bool {
        let out = try? await run(["--no-input", "policy", "rm", "network", "--sandbox", sandbox, "--resource", destination, "--force"],
                                 timeout: 30)
        if out?.ok == true { return true }
        if let rules = await sandboxNetworkRules(sandbox) {
            let host = destination.split(separator: ":").first.map(String.init)
            return !rules.allowed.contains { $0 == destination || $0 == host }
        }
        guard let sandboxes = try? await list(within: 0) else { return false }
        return !sandboxes.contains { $0.name == sandbox }
    }

    /// The last `sbx ls`: when, and the `changes` count it was read at.
    private var recentList: (sandboxes: [Sandbox], at: Date, changes: Int)?

    /// `sbx ls`, or one read in the last `age` seconds with no sbx command
    /// since: every window polls its sandboxes every 5 s, and with their polls
    /// drifting apart each ran its own `sbx ls`.
    func list(within age: TimeInterval) async throws -> [Sandbox] {
        if let recent = recentList, recent.changes == changes, Date.now.timeIntervalSince(recent.at) < age {
            return recent.sandboxes
        }
        return try await list()
    }

    /// `sbx ls --json`
    func list() async throws -> [Sandbox] {
        let startedAt = changes
        let sandboxes = try await listNow()
        if changes == startedAt { recentList = (sandboxes, .now, startedAt) }
        return sandboxes
    }

    private func listNow() async throws -> [Sandbox] {
        let out = try await sharedRun(["ls", "--json"])
        guard out.ok else { throw SbxError.command(out.stderr.isEmpty ? out.stdout : out.stderr) }
        // Older CLIs wrap the list (`{"sandboxes": [...]}`); sbx 0.47+ emits a
        // bare array. Decode whichever top-level value comes first.
        struct ListOutput: Decodable { let sandboxes: [Sandbox] }
        // `sbx` may auto-start the sandboxd daemon on the first cold `ls` and
        // print a startup banner ("Starting sandboxd daemon…") to stdout *before*
        // the JSON. Slice from the first bracket so that preamble doesn't corrupt
        // the decode.
        let stdout = out.stdout
        let isArray = (stdout.firstIndex(of: "[") ?? stdout.endIndex) < (stdout.firstIndex(of: "{") ?? stdout.endIndex)
        guard let json = isArray ? Self.firstJSONArray(in: stdout) : Self.firstJSONObject(in: stdout),
              let data = json.data(using: .utf8) else {
            throw SbxError.parse("ls: no JSON in output: \(out.stdout)")
        }
        do {
            if isArray { return try JSONDecoder().decode([Sandbox].self, from: data) }
            return try JSONDecoder().decode(ListOutput.self, from: data).sandboxes
        } catch {
            throw SbxError.parse("ls json: \(error) (output: \(out.stdout))")
        }
    }

    // MARK: - Exec lifecycle socket

    /// Default location of the sbx Moby-compatible lifecycle socket. The socket
    /// filename is `docker.sock`, but this is the sbx/docker-next endpoint, not a
    /// dependency on Docker Desktop or the Docker CLI.
    static var execLifecycleSocketPath: String {
        URL.homeDirectory.appending(path: ".sbx/run/d/docker.sock").path(percentEncoded: false)
    }

    /// Process lifecycle state for an exec created by the sbx socket API.
    /// This tells us whether the terminal process is alive; agent turn-complete
    /// still comes from the agent transcript/protocol.
    struct ExecLifecycleState: Decodable, Equatable {
        var id: String?
        var running: Bool
        var pid: Int
        var exitCode: Int?
        /// What the exec runs (entrypoint, then arguments), when sbx says.
        var command: [String]?

        enum CodingKeys: String, CodingKey {
            case id
            case running
            case pid
            case exitCode = "exit_code"
            case mobyID = "ID"
            case mobyRunning = "Running"
            case mobyPid = "Pid"
            case mobyExitCode = "ExitCode"
            case mobyProcessConfig = "ProcessConfig"
        }

        private struct ProcessConfig: Decodable {
            var entrypoint: String?
            var arguments: [String]?
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decodeIfPresent(String.self, forKey: .id)
                ?? c.decodeIfPresent(String.self, forKey: .mobyID)
            running = try c.decodeIfPresent(Bool.self, forKey: .running)
                ?? c.decodeIfPresent(Bool.self, forKey: .mobyRunning)
                ?? false
            pid = try c.decodeIfPresent(Int.self, forKey: .pid)
                ?? c.decodeIfPresent(Int.self, forKey: .mobyPid)
                ?? 0
            exitCode = try c.decodeIfPresent(Int.self, forKey: .exitCode)
                ?? c.decodeIfPresent(Int.self, forKey: .mobyExitCode)
            let config = try? c.decodeIfPresent(ProcessConfig.self, forKey: .mobyProcessConfig)
            let command = [config?.entrypoint].compactMap { $0 } + (config?.arguments ?? [])
            self.command = command.isEmpty ? nil : command
        }
    }

    /// Inspect an sbx exec id over the lifecycle socket.
    /// Returns nil when the socket is unavailable, the exec id is gone, or the
    /// response is not parseable.
    func inspectExecLifecycle(id: String,
                              socketPath: String = SbxClient.execLifecycleSocketPath) async -> ExecLifecycleState? {
        guard let raw = await socketGET(path: "/exec/\(id)/json", socketPath: socketPath),
              let json = Self.firstJSONObject(in: raw),
              let data = json.data(using: .utf8),
              let state = try? JSONDecoder().decode(ExecLifecycleState.self, from: data)
        else { return nil }
        if !loggedExecCommands {
            // Whether a terminal's exec is told apart by its launch tag, or only
            // by being the lone new one (`LaunchExecFinder`).
            loggedExecCommands = true
            Log.info(.sbx, state.command == nil
                ? "sbx's exec inspection doesn't say what an exec runs (no ProcessConfig): terminals' execs are told apart by count only"
                : "sbx's exec inspection says what an exec runs (ProcessConfig): terminals' execs are told apart by their launch tag")
        }
        return state
    }

    /// Active exec IDs currently associated with a container, from the sbx
    /// docker-next socket's container inspect response. Returns nil when the
    /// socket/container is unavailable or the response cannot be parsed.
    func activeExecIDs(containerName: String,
                       socketPath: String = SbxClient.execLifecycleSocketPath) async -> Set<String>? {
        let encoded = Self.pathComponent(containerName)
        guard let raw = await socketGET(path: "/containers/\(encoded)/json", socketPath: socketPath),
              let json = Self.firstJSONObject(in: raw),
              let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        if let ids = obj["ExecIDs"] as? [String] { return Set(ids) }
        if obj.keys.contains("ExecIDs") { return [] }
        return nil
    }

    // MARK: - Lifecycle

    /// `sbx run <name>` — start detached. Returns immediately.
    func start(_ name: String) async throws {
        Log.info(.sbx, "$ sbx run \(name) (detached)")
        changes += 1
        let proc = makeProcess(["run", name])
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            Log.error(.sbx, "sbx run \(name) failed to spawn: \(error.localizedDescription)")
            throw error
        }
    }

    /// The berg kit signs in through an sbx secret (`BergHub.secretArguments`):
    /// set, or brought up to date, before a sandbox gets the kit. Without
    /// berg signed in on this Mac there's nothing to give; the kit says so in
    /// the sandbox. Never under tests: it's the user's sbx.
    func signInToBerg(for kits: [String], hub: BergHub? = BergHub.current()) async {
        guard kits.contains(where: BergHub.isKit),
              !AutomatedRun.isActive, !AppDelegate.isHostingTests else { return }
        guard let hub else {
            return Log.info(.sbx, "berg kit: berg isn't signed in on this Mac (berg login <hub>); the sandbox's berg won't be")
        }
        do {
            let out = try await run(hub.secretArguments())
            if !out.ok { Log.info(.sbx, "berg kit: sbx didn't take the sign-in secret: \(out.stderr.isEmpty ? out.stdout : out.stderr)") }
        } catch {
            Log.info(.sbx, "berg kit: sign-in secret: \(error.localizedDescription)")
        }
    }

    /// `sbx stop <name>`
    @discardableResult
    func stop(_ name: String) async throws -> CommandOutput {
        try await run(["stop", name])
    }

    /// `sbx rm -f <name>`
    @discardableResult
    func remove(_ name: String) async throws -> CommandOutput {
        try await run(["rm", "-f", name])
    }

    /// Rebuild an arbitrary listed sandbox from what it was built with: stop →
    /// rm → recreate with the same agent, mounts (the specs from `sbx ls`) and
    /// kits (`sbx inspect`, read first: a kit list that can't be read leaves
    /// the sandbox as it is, rather than bring it back without them).
    @discardableResult
    func rebuildSandbox(_ sandbox: Sandbox) async throws -> Sandbox {
        let kind = AgentKind(rawValue: sandbox.agent)
        if let error = Self.cannotRecreate(kind, sandbox: sandbox.name) { throw error }
        guard let inspection = await inspect(sandbox.name) else {
            throw SbxError.command("Couldn’t read the kits of “\(sandbox.name)”, so it was left as it is. Try again.")
        }
        let kits = (inspection.kits ?? []).map { KitStore.bundledKitName($0) ?? $0 }
        Log.info(.sbx, "rebuilding sandbox “\(sandbox.name)” (\(sandbox.agent)) with kits \(kits)")
        await signInToBerg(for: kits)
        _ = try? await stop(sandbox.name)
        _ = try? await remove(sandbox.name)
        return try await createBuildingKits(Self.recreateArguments(sandbox, kits: kits), cwd: sandbox.primaryWorkdir,
                                            name: sandbox.name, waitForKitSetup: !kits.isEmpty)
    }

    /// `sbx create` for a sandbox being rebuilt with `kits`.
    nonisolated static func recreateArguments(_ sandbox: Sandbox, kits: [String],
                                              hub: BergHub? = BergHub.current()) -> [String] {
        let agent = AgentKind(rawValue: sandbox.agent).createReference
        return ["create", "--no-progress", "--name", sandbox.name]
            // (Never the agent's own kit as a --kit too: sbx refuses a sandbox kit there.)
            + kits.filter { $0 != agent }.flatMap { ["--kit", KitStore.resolve($0)] }
            + KitStore.kitArguments(for: kits, hub: hub)
            + [agent] + sandbox.workspaces
    }

    /// Why `agent`'s sandbox `name` can't be recreated, if it can't. A kit
    /// agent is recreated from its kit, when it's a registered one; sbx can't
    /// create one from its bare name, so its sandbox mustn't be taken down first.
    nonisolated static func cannotRecreate(_ agent: AgentKind, sandbox name: String) -> SbxError? {
        guard !agent.isBuiltin, AgentProfileStore.profile(for: agent)?.kitRef == nil else { return nil }
        return SbxError.command("“\(name)” runs the custom agent “\(agent.rawValue)”, whose kit isn’t "
            + "registered here, so it can’t be recreated. Add the agent’s kit under Folder Settings ▸ Kits ▸ Custom Agents, then rebuild.")
    }

    // MARK: - Workspace container lifecycle (Phase 1)

    /// `sbx create --no-progress --name <name> <agent> <mounts…>`
    ///
    /// Builds the container for one agent of a `Workspace` from its
    /// policy-resolved `mounts` (first entry = the rw workspace root). Run
    /// from the root so `sbx` derives a sensible workdir.
    ///
    /// `onExists`: called as soon as the sandbox shows up (before any kit
    /// setup finishes), so a quit meanwhile doesn't leave it unrecorded.
    /// `onProgress`: sbx's progress lines as they come (else it prints none).
    @discardableResult
    func create(workspace: Workspace, agent: AgentKind, name: String,
                mounts: [MountSpec], kits: [String] = [],
                onProgress: ProgressHandler? = nil,
                onExists: (@MainActor @Sendable () -> Void)? = nil) async throws -> Sandbox {
        var args = ["create"] + (onProgress == nil ? ["--no-progress"] : []) + ["--name", name]
        // Base image channel: nil = sbx's default (stable) template; the tag is
        // pulled fresh either way (sbx defaults to --pull always).
        if let template = workspace.templateImage(for: agent) { args += ["-t", template] }
        // A private clone of the repo instead of the folder (only for a repo).
        if workspace.cloneRepo,
           FileManager.default.fileExists(atPath: workspace.rootURL.appending(path: ".git").path(percentEncoded: false)) {
            args.append("--clone")
        }
        // (Never the agent's own kit as a --kit too: sbx refuses a sandbox kit there.)
        args += kits.filter { $0 != agent.createReference }.flatMap { ["--kit", KitStore.resolve($0)] }
        args += KitStore.kitArguments(for: kits)
        await signInToBerg(for: kits)
        args.append(agent.createReference)   // a custom agent is created from its kit
        args += mounts.map(\.spec)
        return try await createBuildingKits(args, cwd: workspace.rootURL.path(percentEncoded: false),
                                            name: name, waitForKitSetup: !kits.isEmpty,
                                            onProgress: onProgress, onExists: onExists)
    }

    /// `createAndPoll`, waiting its turn for sbx's kit builder when it builds
    /// a kit (`KitBuildQueue`): held until the sandbox shows up, which it does
    /// once its kits are built. A stuck builder is replaced and the create tried again.
    private func createBuildingKits(_ args: [String], cwd: String?, name: String, waitForKitSetup: Bool,
                                    onProgress: ProgressHandler? = nil,
                                    onExists: (@MainActor @Sendable () -> Void)? = nil) async throws -> Sandbox {
        let builds = Self.kitArguments(in: args).contains(where: KitBuildQueue.buildsFromSource)
        let ticket = builds ? await waitForKitBuilder(for: name, onProgress: onProgress) : nil
        var retried = false
        while true {
            do {
                let sandbox = try await createAndPoll(args, cwd: cwd, name: name, waitForKitSetup: waitForKitSetup,
                                                      onProgress: onProgress, onExists: onExists,
                                                      onRunning: { await ticket?.release() })
                await ticket?.release()
                return sandbox
            } catch {
                // A builder left stuck (by builds run together, by sbx elsewhere), or
                // refused over an older sbx's build cache: a fresh one, and once more — if the create stopped before there was a sandbox.
                if ticket != nil, !retried, KitBuildQueue.needsNewBuilder(error.localizedDescription),
                   let listed = try? await list(), !listed.contains(where: { $0.name == name }) {
                    retried = true
                    await resetKitBuilder(onProgress: onProgress)
                    continue
                }
                await ticket?.release()
                throw error
            }
        }
    }

    /// The kits an `sbx create` is given (each `--kit`'s value).
    nonisolated static func kitArguments(in args: [String]) -> [String] {
        zip(args, args.dropFirst()).compactMap { $0 == "--kit" ? $1 : nil }
    }

    /// The kit builder for `name`'s build, saying so while another build has it.
    private func waitForKitBuilder(for name: String, onProgress: ProgressHandler?) async -> KitBuildQueue.Ticket {
        await kitBuilds.acquire {
            Log.info(.sbx, "“\(name)” waits for another kit build to finish")
            await onProgress?(["Waiting for another sandbox's kit build to finish…"])
        }
    }

    /// `sbx kit builder rm --force`: a stuck builder (and its build cache)
    /// goes; the next build makes a new one. Only while holding `kitBuilds`.
    private func resetKitBuilder(onProgress: ProgressHandler?) async {
        Log.error(.sbx, "sbx's kit builder is stuck or refused; removing it and building again")
        await onProgress?(["sbx's kit builder is stuck; starting a new one and building again…"])
        let out = try? await run(["kit", "builder", "rm", "--force"], timeout: 120)
        if out?.ok != true { Log.error(.sbx, "sbx kit builder rm failed: \(out?.stderr ?? "didn't run")") }
    }

    /// Build kits in a builder under another name from now on
    /// (`KitBuilderOverride`): its address joins the sources sbx allows, whose
    /// other entries stay as they are, then every sbx call names it.
    func useNewKitBuilder() async throws {
        try await allowKits(from: KitBuilderOverride.source)
        KitBuilderOverride.isOn = true
        Log.info(.sbx, "kits build with \(KitBuilderOverride.image) from now on")
    }

    /// Where sbx takes kits from now; nil when it doesn't say.
    func allowedKitSources() async -> [String]? {
        guard let read = try? await run(["--no-input", "settings", "get", "--json", KitSources.setting], timeout: 30),
              read.ok else { return nil }
        return KitSources.allowed(in: read.stdout)
    }

    /// Have sbx take kits from `source` too. Its other sources stay as they are.
    func allowKits(from source: String) async throws {
        let setting = KitSources.setting
        let read = try await run(["--no-input", "settings", "get", "--json", setting], timeout: 30)
        guard read.ok, let sources = KitSources.allowed(in: read.stdout) else {
            Log.error(.sbx, "couldn't read \(setting): \(read.stderr) \(read.stdout)")
            throw SbxError.command("Couldn’t read sbx’s list of allowed kit sources (\(setting)), so nothing was changed."
                + (read.stderr.isEmpty ? "" : "\n\n" + Self.clean(read.stderr)))
        }
        guard let value = KitSources.adding(source, to: sources) else { return }
        let write = try await run(["--no-input", "settings", "set", setting, value], timeout: 30)
        guard write.ok else { throw SbxError.command("sbx didn’t allow kits from \(source):\n\n" + Self.clean(write.stderr)) }
        Log.info(.sbx, "sbx takes kits from \(source) too")
        // sbx takes a new setting up within about five seconds.
        try? await Task.sleep(for: .seconds(6))
    }

    /// Kick off an `sbx create …` invocation without blocking on it (`sbx create`
    /// doesn't always exit promptly — it can keep its stdio open via the
    /// long-lived daemon), then poll `sbx ls` once a second until the named
    /// sandbox is running. If the create process dies non-zero before the
    /// sandbox appears, its stderr is thrown instead of waiting out the timeout.
    private func createAndPoll(_ args: [String], cwd: String?,
                               name: String, waitForKitSetup: Bool = false,
                               onProgress: ProgressHandler? = nil,
                               onExists: (@MainActor @Sendable () -> Void)? = nil,
                               onRunning: (@Sendable () async -> Void)? = nil) async throws -> Sandbox {
        Log.info(.sbx, "creating “\(name)”: sbx \(args.joined(separator: " "))")
        changes += 1
        defer { changes += 1 }
        let proc = makeProcess(args)
        if let cwd { proc.currentDirectoryURL = URL(filePath: cwd) }
        proc.standardInput = FileHandle.nullDevice
        // Capture stderr (and stdout, its progress) to a temp *file*, not a Pipe: `sbx create` starts the
        // long-lived sandboxd daemon, which inherits this process's stderr fd. A
        // pipe write-end held open by the daemon never EOFs and stalls Foundation's
        // shared FileHandle/Process callback queue, which then wedges termination
        // delivery for *other* concurrent `sbx` calls (e.g. the `ls` the launch
        // flow runs right after). A file fd is harmless to inherit.
        let errURL = URL.temporaryDirectory
            .appending(path: "sbx-create-\(name)-\(UUID().uuidString).err")
        FileManager.default.createFile(atPath: errURL.path(percentEncoded: false), contents: nil)
        guard let errHandle = try? FileHandle(forWritingTo: errURL) else {
            throw SbxError.spawn("could not open stderr capture for create “\(name)”")
        }
        proc.standardError = errHandle
        // Its progress, when someone's following it; nowhere otherwise.
        let outURL = errURL.deletingPathExtension().appendingPathExtension("out")
        var outHandle: FileHandle?
        if onProgress != nil {
            FileManager.default.createFile(atPath: outURL.path(percentEncoded: false), contents: nil)
            outHandle = try? FileHandle(forWritingTo: outURL)
        }
        proc.standardOutput = outHandle ?? FileHandle.nullDevice
        let cleanup: @Sendable () -> Void = { [outHandle] in
            try? errHandle.close()
            try? outHandle?.close()
            try? FileManager.default.removeItem(at: errURL)
            try? FileManager.default.removeItem(at: outURL)
        }

        let state = ProcState()
        proc.terminationHandler = { p in
            Log.info(.sbx, "create “\(name)” process exited \(p.terminationStatus)")
            state.finish(p.terminationStatus)
        }
        do {
            try proc.run()
        } catch {
            cleanup()
            Log.error(.sbx, "create “\(name)” failed to spawn: \(error.localizedDescription)")
            throw SbxError.spawn("\(sbx) \(args.joined(separator: " ")): \(error)")
        }
        // Following the output until this returns, then what's left of it.
        let tail = onProgress.map { Self.follow([outURL, errURL], to: $0) }
        func endTail() async {
            tail?.cancel()
            await tail?.value
        }

        let failure: @Sendable () -> String? = {
            guard let code = state.exitCode, code != 0 else { return nil }
            let err = Self.clean((try? String(contentsOf: errURL, encoding: .utf8)) ?? "")
            return err.isEmpty ? "sbx create failed (exit \(code))." : err
        }
        do {
            var sandbox = try await waitUntilRunning(name: name, failureMessage: failure)
            await onRunning?()
            if let onExists { await onExists() }
            // A kit's install steps run after the sandbox first shows as
            // running, and sbx restarts it when they're done: anything started
            // in it before then dies with it. So it's up once `sbx create` is done.
            // (The process check backs up the termination handler.)
            if waitForKitSetup, state.exitCode == nil, proc.isRunning {
                Log.info(.sbx, "“\(name)” is running; waiting for sbx create to finish (kit setup)")
                let deadline = Date.now.addingTimeInterval(15 * 60)
                while state.exitCode == nil, proc.isRunning, Date.now < deadline {
                    try await Task.sleep(for: .milliseconds(500))
                }
                if let message = failure() { throw SbxError.command(message) }
                sandbox = try await waitUntilRunning(name: name, failureMessage: failure)
            }
            await endTail()
            cleanup()
            return sandbox
        } catch {
            await endTail()
            cleanup()
            throw error
        }
    }

    /// Lines of progress, delivered in order a few times a second.
    typealias ProgressHandler = @MainActor @Sendable ([String]) -> Void

    /// Read what's written to `files` as they grow, and hand each batch of
    /// whole lines to `handler`; once cancelled, one last read (and any last
    /// line without its newline) before it ends.
    private static func follow(_ files: [URL], to handler: @escaping ProgressHandler) -> Task<Void, Never> {
        Task.detached(priority: .utility) {
            let handles = files.map { try? FileHandle(forReadingFrom: $0) }
            defer { for h in handles { try? h?.close() } }
            var splitters = Array(repeating: BuildLog.LineSplitter(), count: files.count)
            func read(final: Bool) async {
                var lines: [String] = []
                for i in handles.indices {
                    guard let h = handles[i] else { continue }
                    while let data = try? h.read(upToCount: 1 << 16), !data.isEmpty {
                        lines += splitters[i].feed(data)
                    }
                    if final { lines += splitters[i].flush() }
                }
                if !lines.isEmpty { await handler(lines) }
            }
            while !Task.isCancelled {
                await read(final: false)
                try? await Task.sleep(for: .milliseconds(250))
            }
            await read(final: true)
        }
    }

    /// Poll `sbx ls` every second until `name` is present and running, returning
    /// it. `failureMessage` is consulted each tick — returning non-nil throws it
    /// (used to bail out early when the create process dies). Times out at 4 min.
    func waitUntilRunning(name: String, timeout: TimeInterval = 240,
                          failureMessage: @escaping () -> String? = { nil }) async throws -> Sandbox {
        let deadline = Date.now.addingTimeInterval(timeout)
        while Date.now < deadline {
            try await Task.sleep(for: .seconds(1))
            if let sb = try? await status(name: name), sb.isRunning {
                Log.info(.sbx, "sandbox “\(name)” is running")
                return sb
            }
            if let message = failureMessage() {
                Log.error(.sbx, "sandbox “\(name)” create failed: \(message)")
                throw SbxError.command(message)
            }
        }
        Log.error(.sbx, "timed out waiting for sandbox “\(name)” to start")
        throw SbxError.command("Timed out waiting for sandbox “\(name)” to start.")
    }

    /// Tear the container down and recreate it: `stop` → `rm -f` → `create`.
    /// Used when the mount set (or other create-time config) changes.
    @discardableResult
    func rebuild(workspace: Workspace, agent: AgentKind, name: String,
                 mounts: [MountSpec], kits: [String] = [], onProgress: ProgressHandler? = nil) async throws -> Sandbox {
        if let error = Self.cannotRecreate(agent, sandbox: name) { throw error }
        _ = try? await stop(name)
        _ = try? await remove(name)
        return try await create(workspace: workspace, agent: agent, name: name, mounts: mounts, kits: kits,
                                onProgress: onProgress)
    }

    /// Status of a single named container, or `nil` if it does not exist.
    func status(name: String) async throws -> Sandbox? {
        try await list().first { $0.name == name }
    }

    // MARK: - MCP servers from the Mac

    /// The Mac's Xcode, as sbx knows it once registered
    /// (`sbx mcp add xcode --command xcrun --args mcpbridge`): a folder's new
    /// sandboxes get it once you allow it (`WorkspaceConfig.usesXcode`), so
    /// their agents can build and test through Xcode
    /// (`scripts/xcode-sandbox.py`, docs/xcode-from-a-sandbox.md).
    nonisolated static let xcodeMCPServer = "xcode"

    /// The MCP servers registered with sbx (`sbx mcp ls`), or none when it can't say.
    func registeredMCPServers() async -> Set<String> {
        guard let out = try? await run(["mcp", "ls"], routine: true), out.ok else { return [] }
        return Self.mcpServerNames(fromList: out.stdout)
    }

    /// The names in `sbx mcp ls`'s table: a `NAME TYPE URL/COMMAND` header, then
    /// a server a line (a daemon's startup banner ahead of the header is skipped).
    nonisolated static func mcpServerNames(fromList output: String) -> Set<String> {
        var names: Set<String> = []
        var pastHeader = false
        for line in output.split(whereSeparator: \.isNewline) {
            let columns = line.split(whereSeparator: \.isWhitespace)
            guard let first = columns.first else { continue }
            if !pastHeader {
                pastHeader = first == "NAME"
                continue
            }
            names.insert(String(first))
        }
        return names
    }

    /// Serve a registered server in a sandbox (`sbx mcp load <server> --sandbox <name>`).
    func loadMCP(server: String, sandbox: String) async throws {
        let out = try await run(["mcp", "load", server, "--sandbox", sandbox], timeout: 60)
        if !out.ok { throw SbxError.command(out.stderr.isEmpty ? out.stdout : out.stderr) }
    }

    /// Publish a sandbox's port on this Mac (`sbx ports <name> --publish`): on
    /// the same port, or if something here has that one, a free one.
    func publishPort(_ port: Int, of sandbox: String) async throws {
        var out = try await run(["ports", sandbox, "--publish", "\(port):\(port)"], timeout: 30)
        if !out.ok { out = try await run(["ports", sandbox, "--publish", "\(port)"], timeout: 30) }
        if !out.ok { throw SbxError.command(out.stderr.isEmpty ? out.stdout : out.stderr) }
    }

    // MARK: - Files into a sandbox

    /// Where pasted images go inside a sandbox: its own /tmp, so nothing lands
    /// in the user's project (gone when the sandbox is recreated).
    nonisolated static let pasteDirectory = "/tmp/sandshell-paste"

    /// Write `data` to `name` in `pasteDirectory` inside `container` (as its
    /// agent user), pruning pastes older than a week. True once it's there.
    /// The bytes go in through a temp file on stdin, not a pipe.
    nonisolated static func writePaste(_ data: Data, named name: String, container: String) async -> Bool {
        let staged = URL.temporaryDirectory.appending(path: "sandshell-paste-\(UUID().uuidString)")
        guard (try? data.write(to: staged)) != nil, let input = try? FileHandle(forReadingFrom: staged) else { return false }
        defer { try? input.close(); try? FileManager.default.removeItem(at: staged) }
        let dir = pasteDirectory
        let script = "mkdir -p \(dir) && find \(dir) -type f -mtime +7 -delete 2>/dev/null; "
            + "cat > \(dir)/\(SbxCommand.shellQuote(name))"
        let p = Process()
        p.executableURL = URL(filePath: PathFixer.sbxPath())
        p.arguments = ["exec", "-i", container, "sh", "-c", script]
        p.standardInput = input
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        return await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            p.terminationHandler = { done.resume(returning: $0.terminationStatus == 0) }
            do { try p.run() } catch { done.resume(returning: false) }
        }
    }

    // MARK: - Session process reaping

    /// Kill a session's processes inside its sandbox (by `SbxCommand.ProcessTag`
    /// env), since they outlive the host-side `sbx exec`. Fire-and-forget from
    /// sync teardown paths; `waitForReaps` lets app quit give them a moment.
    @discardableResult
    nonisolated static func reapSessionProcesses(container: String, match: String, immediate: Bool = false,
                                                 sparing: String? = nil) -> Process? {
        let p = Process()
        p.executableURL = URL(filePath: PathFixer.sbxPath())
        p.arguments = ["exec", container, "sh", "-c", SbxCommand.reapScript(match: match, immediate: immediate, sparing: sparing)]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        // Finished ones go as new ones come: kept to the quit, the list held
        // every reap of the app's life.
        reaps.withLock { list in
            list.removeAll { !$0.isRunning }
            list.append(p)
        }
        return p
    }

    /// Same, awaited — used before (re)launching a session so leftovers from a
    /// crash/kill can't share its conversation with the new process. Waits for
    /// this reap itself (a slow `sbx exec` included): one still scanning after
    /// the relaunch would kill the new process too, if it matches it. Past
    /// `timeout` the reap is stopped rather than left to land late.
    nonisolated static func reapSessionProcessesAndWait(container: String, match: String, immediate: Bool = false,
                                                        sparing: String? = nil, timeout: TimeInterval = 45) async {
        // Unstructured, so a cancelled caller still waits out the reap.
        await Task {
            guard let p = reapSessionProcesses(container: container, match: match, immediate: immediate,
                                               sparing: sparing) else { return }
            let deadline = Date.now.addingTimeInterval(timeout)
            while p.isRunning, Date.now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
            if p.isRunning {
                Log.error(.sbx, "reap in \(container) still running after \(Int(timeout))s; stopping it")
                p.terminate()
            }
        }.value
    }

    /// Block until in-flight reaps finish or `timeout` passes (app quit).
    nonisolated static func waitForReaps(timeout: TimeInterval) {
        let deadline = Date.now.addingTimeInterval(timeout)
        while Date.now < deadline {
            let running = reaps.withLock { list -> Bool in
                list.removeAll { !$0.isRunning }
                return !list.isEmpty
            }
            if !running { return }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    private static let reaps = Mutex<[Process]>([])

    /// Sessions this app run made that haven't launched yet: no process in a
    /// sandbox can carry their tag, so their first launch has nothing to reap.
    private static let unlaunched = Mutex<Set<UUID>>([])

    nonisolated static func sessionCreated(_ id: UUID) { unlaunched.withLock { _ = $0.insert(id) } }

    /// Whether this is `id`'s first launch since this run made it (it isn't, from now on).
    nonisolated static func takeFirstLaunch(_ id: UUID) -> Bool { unlaunched.withLock { $0.remove(id) != nil } }

    // MARK: - Launches first

    /// Session launches (chat or terminal) under way, by session, and when each
    /// began. A launch's `sbx exec` takes two or three times as long with other
    /// sbx calls beside it (each takes the same hub-credential lock), so the
    /// reads a window starts as it opens and nobody waits on — kit startup, kit
    /// drift, the sandbox probe, its policy — hold off until the launches are
    /// up, or `launchHoldLimit` after one began (a launch that never says so).
    private static let launches = Mutex<[UUID: Date]>([:])
    nonisolated static let launchHoldLimit: TimeInterval = 5

    /// `id` is launching (again: the hold restarts from now).
    nonisolated static func launchBegan(_ id: UUID) { launches.withLock { $0[id] = .now } }

    /// `id` is up, or won't be.
    nonisolated static func launchSettled(_ id: UUID) { launches.withLock { _ = $0.removeValue(forKey: id) } }

    /// Whether a launch is under way, as of `now`.
    nonisolated static func launchUnderway(now: Date = .now) -> Bool {
        launches.withLock { $0.values.contains { now.timeIntervalSince($0) < launchHoldLimit } }
    }

    /// Wait for the launches under way: for reads that can come a moment later.
    nonisolated static func afterLaunches() async {
        while launchUnderway() { try? await Task.sleep(for: .milliseconds(100)) }
    }

    /// Whether sbx holds an Anthropic credential (API key or OAuth) for this
    /// sandbox — global or scoped to it. When it does, sbx's proxy attaches the
    /// real credential to the agent's API requests and refreshes OAuth on the
    /// host, once, for every sandbox.
    func hasAnthropicSecret(sandbox: String) async -> Bool {
        await hasServiceSecret("anthropic", sandbox: sandbox)
    }

    /// Where sbx's Anthropic credentials apply to `sandbox`: a global one (its
    /// proxy puts it on every sandbox's requests to Anthropic, over any sign-in
    /// inside), and one scoped to this sandbox (which wins over the global).
    func anthropicSecretScopes(sandbox: String) async -> (global: Bool, own: Bool) {
        struct Listing: Decodable {
            struct Secret: Decodable { let scope: String; let name: String }
            let secrets: [Secret]
        }
        guard let out = try? await sharedRun(["secret", "ls", "--json", "--service", "anthropic"]), out.ok,
              let json = Self.firstJSONObject(in: out.stdout), let data = json.data(using: .utf8),
              let listing = try? JSONDecoder().decode(Listing.self, from: data) else { return (false, false) }
        let anthropic = listing.secrets.filter { $0.name == "anthropic" }
        return (anthropic.contains { $0.scope == "global" }, anthropic.contains { $0.scope == sandbox })
    }

    /// Whether sbx holds a credential for `service` (`anthropic`, `openai`,
    /// `google`, …) that applies to this sandbox — global or scoped to it.
    func hasServiceSecret(_ service: String, sandbox: String) async -> Bool {
        let key = "\(service)\u{0}\(sandbox)"
        if let (value, at) = secretCache[key], Date.now.timeIntervalSince(at) < 30 { return value }
        struct Listing: Decodable {
            struct Secret: Decodable { let scope: String; let name: String }
            let secrets: [Secret]
        }
        var found = false
        if let out = try? await sharedRun(["secret", "ls", "--json", "--service", service]), out.ok,
           let json = Self.firstJSONObject(in: out.stdout), let data = json.data(using: .utf8),
           let listing = try? JSONDecoder().decode(Listing.self, from: data) {
            found = listing.secrets.contains { $0.name == service && ($0.scope == "global" || $0.scope == sandbox) }
        }
        secretCache[key] = (found, Date.now)
        return found
    }

    // MARK: - Kits

    /// `sbx kit inspect <ref> --json` — metadata for a directory, zip, or OCI kit
    /// reference (pulls the kit for OCI refs, so this can take a few seconds).
    /// Returns nil when the reference can't be inspected.
    func kitInspect(_ ref: String) async -> KitInspection? {
        guard let out = try? await run(["kit", "inspect", KitStore.resolve(ref), "--json"], timeout: 90), out.ok,
              let json = Self.firstJSONObject(in: out.stdout),
              let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(KitInspection.self, from: data)
    }

    /// `sbx inspect <name> --json` — what the sandbox was actually built with
    /// (notably its kit list, which `sbx ls` doesn't report). Nil when the
    /// sandbox doesn't exist or the output can't be read.
    func inspect(_ name: String) async -> SandboxInspection? {
        guard let out = try? await run(["inspect", name, "--json"], routine: true), out.ok,
              let json = Self.firstJSONObject(in: out.stdout),
              let data = json.data(using: .utf8),
              var info = try? JSONDecoder().decode(SandboxInspection.self, from: data) else { return nil }
        // sbx 0.51 lists a built-in agent's own kit (`docker.io/sbx/claude@sha256:…`)
        // among the kits: that's how the sandbox was made, not a kit added to it.
        if let agent = info.agent { info.kits = info.kits?.filter { !Self.isAgentsOwnKit($0, agent: agent) } }
        return info
    }

    nonisolated static func isAgentsOwnKit(_ ref: String, agent: String) -> Bool {
        ref.hasPrefix("docker.io/sbx/\(agent)@") || ref.hasPrefix("docker.io/sbx/\(agent):")
    }

    /// `sbx kit add <name> <ref>` (experimental): recreates the container with
    /// `ref` appended to its kit list, keeping kit-owned volumes (agent state).
    /// sbx refuses — non-zero exit, sandbox left as it was — for sandboxes that
    /// predate the feature and for kits the recreate can't apply yet (files,
    /// published ports, credentials…); the caller then rebuilds instead.
    /// Output goes to temp files rather than pipes for the same reason as
    /// `createAndPoll`: the recreate (re)starts the sandbox, and a helper that
    /// inherits a pipe fd would stall Foundation's shared callback queue.
    func kitAdd(sandbox name: String, ref: String, cwd: String,
                onProgress: ProgressHandler? = nil) async throws -> CommandOutput {
        guard KitBuildQueue.buildsFromSource(KitStore.resolve(ref)) else {
            return try await runKitAdd(sandbox: name, ref: ref, cwd: cwd, onProgress: onProgress)
        }
        // It builds the kit first: one build at a time, and a stuck builder replaced
        // (sbx refused before changing the sandbox, so it's tried once more).
        let ticket = await waitForKitBuilder(for: name, onProgress: onProgress)
        do {
            var out = try await runKitAdd(sandbox: name, ref: ref, cwd: cwd, onProgress: onProgress)
            if !out.ok, KitBuildQueue.needsNewBuilder(out.stderr + "\n" + out.stdout) {
                await resetKitBuilder(onProgress: onProgress)
                out = try await runKitAdd(sandbox: name, ref: ref, cwd: cwd, onProgress: onProgress)
            }
            await ticket.release()
            return out
        } catch {
            await ticket.release()
            throw error
        }
    }

    private func runKitAdd(sandbox name: String, ref: String, cwd: String,
                           onProgress: ProgressHandler?) async throws -> CommandOutput {
        let args = ["kit", "add", name, KitStore.resolve(ref)] + KitStore.kitArguments(for: [ref])
        await signInToBerg(for: [ref])
        Log.info(.sbx, "$ sbx \(args.joined(separator: " "))")
        changes += 1
        defer { changes += 1 }
        let started = Date.now
        let proc = makeProcess(args)
        proc.currentDirectoryURL = URL(filePath: cwd)
        proc.standardInput = FileHandle.nullDevice
        let outURL = URL.temporaryDirectory.appending(path: "sbx-kit-add-\(UUID().uuidString).out")
        let errURL = URL.temporaryDirectory.appending(path: "sbx-kit-add-\(UUID().uuidString).err")
        FileManager.default.createFile(atPath: outURL.path(percentEncoded: false), contents: nil)
        FileManager.default.createFile(atPath: errURL.path(percentEncoded: false), contents: nil)
        guard let outHandle = try? FileHandle(forWritingTo: outURL),
              let errHandle = try? FileHandle(forWritingTo: errURL) else {
            throw SbxError.spawn("could not open output capture for kit add “\(name)”")
        }
        proc.standardOutput = outHandle
        proc.standardError = errHandle
        defer {
            try? outHandle.close()
            try? errHandle.close()
            try? FileManager.default.removeItem(at: outURL)
            try? FileManager.default.removeItem(at: errURL)
        }

        // Its output as it comes, for someone following the recreate.
        let tail = onProgress.map { Self.follow([outURL, errURL], to: $0) }
        func endTail() async {
            tail?.cancel()
            await tail?.value
        }
        let status: Int32
        do {
            status = try await withCheckedThrowingContinuation { cont in
                let once = ResumeOnce()
                let timeout = TaskHolder()
                proc.terminationHandler = { p in
                    guard once.claim() else { return }
                    timeout.task?.cancel()
                    cont.resume(returning: p.terminationStatus)
                }
                // Backstop: a recreate normally takes seconds; a wedged one shouldn't
                // leave the rebuild spinner up forever. Set before `run()`, so the
                // termination handler always finds it to cancel.
                timeout.task = Task.detached { [weak proc] in
                    try? await Task.sleep(for: .seconds(300), clock: .suspending)
                    guard once.claim() else { return }
                    if proc?.isRunning == true { proc?.terminate() }
                    cont.resume(throwing: SbxError.command("sbx kit add timed out after 300s"))
                }
                do {
                    try proc.run()
                } catch {
                    guard once.claim() else { return }
                    timeout.task?.cancel()
                    cont.resume(throwing: SbxError.spawn("\(sbx) \(args.joined(separator: " ")): \(error)"))
                }
            }
        } catch {
            await endTail()
            throw error
        }
        await endTail()
        let out = Self.clean((try? String(contentsOf: outURL, encoding: .utf8)) ?? "")
        let err = Self.clean((try? String(contentsOf: errURL, encoding: .utf8)) ?? "")
        let ms = Int(Date.now.timeIntervalSince(started) * 1000)
        if status == 0 {
            Log.info(.sbx, "→ sbx kit add ok (\(ms)ms)")
        } else {
            Log.error(.sbx, "→ sbx kit add exit \(status) (\(ms)ms): \(err.isEmpty ? out : err)")
        }
        return CommandOutput(stdout: out, stderr: err, status: status)
    }

    // MARK: - In-sandbox reads

    /// Run a short shell script inside a running sandbox; nil if it fails.
    func exec(inSandbox name: String, script: String) async -> String? {
        guard let out = try? await run(["exec", name, "sh", "-c", script], routine: true, timeout: 20), out.ok
        else { return nil }
        return out.stdout
    }

    /// What was added to a sandbox since it was made (`SandboxChanges`): what
    /// was installed in it, and the hosts allowed or blocked for it alone.
    /// Starts the sandbox if it's stopped (`sbx exec` does). Whichever of the
    /// two can't be read is said in the notes, so it's never lost unsaid.
    func readChanges(inSandbox name: String) async throws -> SandboxChanges {
        var rules = await sandboxNetworkRules(name)
        // Hosts allowed for an hour aren't to be kept for good in a kit.
        let forNow = NetworkAllowances().destinations(in: name)
        rules?.allowed.removeAll { forNow.contains($0) }
        var changes: SandboxChanges
        do { changes = try await readInstalled(inSandbox: name) } catch {
            guard let rules, !(rules.allowed.isEmpty && rules.blocked.isEmpty) else { throw error }
            changes = SandboxChanges(notes: ["what was installed in it (couldn’t be read: \(error.localizedDescription))"])
        }
        if let rules { changes.add(rules) } else {
            changes.notes.append("hosts allowed or blocked for it (sbx couldn’t list its network rules)")
        }
        return changes
    }

    /// `sbx policy ls <name> --json`: the rules that are this sandbox's own;
    /// nil when sbx can't say.
    private func sandboxNetworkRules(_ name: String) async -> SandboxChanges.NetworkRules? {
        guard let out = try? await run(["policy", "ls", name, "--json"], routine: true, timeout: 15), out.ok else { return nil }
        return SandboxChanges.networkRules(policy: out.stdout)
    }

    private func readInstalled(inSandbox name: String) async throws -> SandboxChanges {
        let out = try await run(["exec", name, "sh", "-c", SandboxChanges.probeScript], timeout: 120)
        if !out.ok, !out.stdout.contains("{") {
            throw SbxError.command(out.stderr.isEmpty ? "sbx exec failed (\(out.status))" : out.stderr)
        }
        return try SandboxChanges.parse(out.stdout)
    }

    /// Read a file from inside a running sandbox (`sbx exec <name> cat <path>`).
    /// Routine (not logged per call, bounded timeout) — used for polling the kit
    /// startup log. Throws if the sandbox isn't running or the file is missing.
    func readFile(inSandbox name: String, path: String) async throws -> String {
        let out = try await run(["exec", name, "cat", path], routine: true, timeout: 20)
        if !out.ok { throw SbxError.command(out.stderr.isEmpty ? out.stdout : out.stderr) }
        return out.stdout
    }

    // MARK: - Process plumbing

    /// GET `path` from the unix socket at `socketPath` (via `curl`); nil when
    /// the socket is missing or the request fails. Awaits curl's exit instead
    /// of blocking on it, so the actor serves other calls meanwhile, and reads
    /// the response as it arrives, so one bigger than the pipe buffer can't
    /// stall curl.
    /// A GET on the sbx socket, here in the app (it was a curl process: one
    /// per terminal per check). The body whatever the status, as curl gave it.
    private func socketGET(path: String, socketPath: String) async -> String? {
        guard FileManager.default.fileExists(atPath: socketPath) else { return nil }
        return await Task.detached(priority: .utility) { UnixSocketHTTP.get(path, socket: socketPath) }.value
    }

    private static func pathComponent(_ value: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private func makeProcess(_ args: [String]) -> Process {
        let proc = Process()
        proc.executableURL = URL(filePath: sbx)
        proc.arguments = args
        // Inherit the patched process environment (PATH fix from PathFixer).
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey: "MCP_GATEWAY_URL")
        proc.environment = KitBuilderOverride.apply(to: environment)
        return proc
    }

    /// A routine read, shared with a caller already waiting on the same one
    /// (windows opening together each ask `sbx ls`) — unless something that
    /// may change its answer ran since that one began.
    private func sharedRun(_ args: [String]) async throws -> CommandOutput {
        if let shared = sharedReads[args], shared.changes == changes { return try await shared.task.value }
        let task = Task { try await self.run(args, routine: true) }
        sharedReads[args] = (task, changes)
        defer { if sharedReads[args]?.task == task { sharedReads[args] = nil } }
        return try await task.value
    }

    /// Every sbx invocation is logged (start + outcome). `routine` tags the
    /// high-frequency `ls` poll with a "·" marker so it's easy to filter out, but
    /// it is still recorded — every sbx action goes to the Sandshell log.
    /// Runs `sbx`. `routine` reads (ls/status) get a `timeout`: if termination
    /// delivery is wedged — e.g. a daemon a sibling `sbx create` just spawned is
    /// holding one of our pipe fds open, stalling Foundation's shared callback
    /// queue — the call is killed and surfaced as an error rather than hanging the
    /// UI forever. Non-routine calls (kit inspections, execs, etc.) may legitimately run
    /// long, so they stay unbounded unless a caller passes `timeout`.
    private func run(_ args: [String], cwd: String? = nil,
                     routine: Bool = false, timeout: TimeInterval? = nil) async throws -> CommandOutput {
        if !routine { Log.info(.sbx, "$ sbx \(args.joined(separator: " "))"); changes += 1 }
        defer { if !routine { changes += 1 } }
        let started = Date.now
        let proc = makeProcess(args)
        if let cwd { proc.currentDirectoryURL = URL(filePath: cwd) }
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        let limit = timeout ?? (routine ? 30 : nil)

        // Accumulate output incrementally instead of `readDataToEndOfFile()` at
        // exit: any command may (re)start the long-lived daemon, which
        // inherits these pipe fds and never closes them — so a read-to-EOF would
        // block forever even after `sbx` itself exits. We resolve on termination
        // with whatever was streamed by then, plus what the pipes still hold.
        let outBox = DataBox(), errBox = DataBox()
        outPipe.fileHandleForReading.readabilityHandler = { h in
            if !outBox.drain(h) { h.readabilityHandler = nil }
        }
        errPipe.fileHandleForReading.readabilityHandler = { h in
            if !errBox.drain(h) { h.readabilityHandler = nil }
        }

        let once = ResumeOnce()
        let timeoutHolder = TaskHolder()
        return try await withCheckedThrowingContinuation { cont in
            proc.terminationHandler = { p in
                outPipe.fileHandleForReading.readabilityHandler = nil
                errPipe.fileHandleForReading.readabilityHandler = nil
                guard once.claim() else { return }
                timeoutHolder.task?.cancel()
                // Exit and readability arrive on separate queues in no fixed
                // order: the last chunk may still be in the pipe.
                outBox.drain(outPipe.fileHandleForReading)
                errBox.drain(errPipe.fileHandleForReading)
                let out = Self.clean(String(data: outBox.data, encoding: .utf8) ?? "")
                let err = Self.clean(String(data: errBox.data, encoding: .utf8) ?? "")
                let ms = Int(Date.now.timeIntervalSince(started) * 1000)
                if p.terminationStatus != 0 {
                    Log.error(.sbx, "→ sbx \(args.first ?? "") exit \(p.terminationStatus) (\(ms)ms): \(err.isEmpty ? out : err)")
                } else if !routine {
                    Log.info(.sbx, "→ sbx \(args.first ?? "") ok (\(ms)ms)")
                }
                cont.resume(returning: CommandOutput(stdout: out, stderr: err, status: p.terminationStatus))
            }
            // Timeout backstop: kill a wedged process and resume with an error so
            // the caller's spinner can't hang indefinitely. On the suspending
            // clock, so a command that was running when the Mac slept isn't
            // killed the moment it wakes.
            if let limit {
                timeoutHolder.task = Task.detached { [weak proc] in
                    try? await Task.sleep(for: .seconds(limit), clock: .suspending)
                    guard once.claim() else { return }
                    outPipe.fileHandleForReading.readabilityHandler = nil
                    errPipe.fileHandleForReading.readabilityHandler = nil
                    proc?.terminationHandler = nil
                    if proc?.isRunning == true { proc?.terminate() }
                    Log.error(.sbx, "→ sbx \(args.first ?? "") TIMED OUT after \(Int(limit))s; terminated")
                    cont.resume(throwing: SbxError.command("sbx \(args.first ?? "") timed out after \(Int(limit))s"))
                }
            }
            do {
                try proc.run()
            } catch {
                guard once.claim() else { return }
                timeoutHolder.task?.cancel()
                cont.resume(throwing: SbxError.spawn("\(sbx) \(args.joined(separator: " ")): \(error)"))
            }
        }
    }

    /// Guarantees a continuation is resumed exactly once across the termination
    /// handler, the timeout task, and the spawn-failure path.
    private final class ResumeOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false
        func claim() -> Bool { lock.lock(); defer { lock.unlock() }; if claimed { return false }; claimed = true; return true }
    }

    /// Holds the timeout task so the termination handler can cancel it.
    private final class TaskHolder: @unchecked Sendable {
        var task: Task<Void, Never>?
    }

    /// Thread-safe byte accumulator for async pipe reads (readability handlers
    /// fire on background queues).
    final class DataBox: @unchecked Sendable {
        private var buffer = Data()
        private let lock = NSLock()
        var data: Data { lock.lock(); defer { lock.unlock() }; return buffer }

        /// Reads what `handle`'s pipe holds right now without waiting for more
        /// (the fd is made non-blocking, as a daemon may keep the write end
        /// open); false once the pipe is at end of file. One lock covers the
        /// readability handler's reads and the final one after exit, so they
        /// never interleave.
        @discardableResult
        func drain(_ handle: FileHandle) -> Bool {
            let fd = handle.fileDescriptor
            lock.lock(); defer { lock.unlock() }
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            var chunk = [UInt8](repeating: 0, count: 65_536)
            while true {
                let n = Darwin.read(fd, &chunk, chunk.count)
                if n > 0 { buffer.append(chunk, count: n); continue }
                if n < 0, errno == EINTR { continue }
                return n != 0   // 0: end of file; -1 (EAGAIN): nothing more for now
            }
        }
    }

    /// Thread-safe exit-status holder for a detached process the poller watches.
    private final class ProcState: @unchecked Sendable {
        private var code: Int32?
        private let lock = NSLock()
        func finish(_ status: Int32) { lock.lock(); code = status; lock.unlock() }
        var exitCode: Int32? { lock.lock(); defer { lock.unlock() }; return code }
    }

    /// Drop interactive-shell session noise that login shells print, mirroring
    /// `sbx.rs::is_shell_session_noise`.
    private static func clean(_ s: String) -> String {
        s.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { line in
                let l = line.trimmingCharacters(in: .whitespaces).lowercased()
                return !(l.hasPrefix("restored session:")
                    || l.hasPrefix("saving session")
                    || l.hasPrefix("...copying shared history")
                    || l.hasPrefix("...saving history"))
            }
            .joined(separator: "\n")
    }

    /// Extracts the first balanced top-level JSON object (`{ … }`) from a string,
    /// tolerating any non-JSON preamble (e.g. a daemon-startup banner printed to
    /// stdout) and trailing noise. Returns nil if no object is found.
    static func firstJSONObject(in s: String) -> String? { firstJSONValue(in: s, open: "{", close: "}") }

    /// Like `firstJSONObject`, but for a top-level JSON array (`[ … ]`).
    static func firstJSONArray(in s: String) -> String? { firstJSONValue(in: s, open: "[", close: "]") }

    /// Extracts the first balanced top-level bracketed JSON value, skipping any
    /// non-JSON preamble and trailing noise. Honors string literals and escapes
    /// so brackets inside strings don't throw off the depth count.
    private static func firstJSONValue(in s: String, open: Character, close: Character) -> String? {
        guard let start = s.firstIndex(of: open) else { return nil }
        var depth = 0
        var inString = false
        var escaped = false
        var i = start
        while i < s.endIndex {
            let c = s[i]
            if inString {
                if escaped { escaped = false }
                else if c == "\\" { escaped = true }
                else if c == "\"" { inString = false }
            } else {
                switch c {
                case "\"": inString = true
                case open: depth += 1
                case close:
                    depth -= 1
                    if depth == 0 { return String(s[start...i]) }
                default: break
                }
            }
            i = s.index(after: i)
        }
        return nil
    }
}

enum SbxError: LocalizedError {
    case command(String)
    case parse(String)
    case spawn(String)

    var errorDescription: String? {
        switch self {
        case let .command(m), let .parse(m), let .spawn(m): m
        }
    }
}

/// HTTP/1.0 GETs over a Unix socket (the sbx daemon's Docker-style API):
/// connect, ask, read to the end. Blocks: call off the main thread.
enum UnixSocketHTTP {
    nonisolated static func get(_ path: String, socket socketPath: String, timeout: TimeInterval = 3) -> String? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var wait = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        var noSignal: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let name = Array(socketPath.utf8)
        guard name.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: name)
            buffer[name.count] = 0
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else { return nil }
        let request = Array("GET \(path) HTTP/1.0\r\nHost: localhost\r\nConnection: close\r\n\r\n".utf8)
        var sent = 0
        while sent < request.count {
            let n = request[sent...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            guard n > 0 else { return nil }
            sent += n
        }
        let deadline = Date.now.addingTimeInterval(timeout)
        var response = Data()
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        while Date.now < deadline {
            let n = read(fd, &chunk, chunk.count)
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { break }
            response.append(contentsOf: chunk[0..<n])
            guard response.count < 16 << 20 else { return nil }
        }
        return body(of: response)
    }

    /// The body of an HTTP response (unchunked if it came in chunks); nil if it isn't one.
    nonisolated static func body(of response: Data) -> String? {
        guard let split = response.firstRange(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: response[..<split.lowerBound], as: UTF8.self)
        guard head.hasPrefix("HTTP/") else { return nil }
        var body = Data(response[split.upperBound...])
        let chunked = head.split(separator: "\r\n").contains {
            $0.lowercased().hasPrefix("transfer-encoding:") && $0.lowercased().contains("chunked")
        }
        if chunked {
            var out = Data()
            var rest = body[...]
            while let lineEnd = rest.firstRange(of: Data("\r\n".utf8)) {
                let sizeText = String(decoding: rest[..<lineEnd.lowerBound], as: UTF8.self).split(separator: ";").first ?? ""
                guard let size = Int(sizeText.trimmingCharacters(in: .whitespaces), radix: 16), size > 0 else { break }
                let start = lineEnd.upperBound
                guard rest.distance(from: start, to: rest.endIndex) >= size else { break }
                let end = rest.index(start, offsetBy: size)
                out.append(rest[start..<end])
                rest = rest[end...].dropFirst(2)
            }
            body = out
        }
        return String(data: body, encoding: .utf8)
    }
}
