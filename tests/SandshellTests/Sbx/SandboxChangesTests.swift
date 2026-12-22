import Foundation
import Testing
@testable import Sandshell

struct SandboxChangesTests {
    /// 2026-10-17 21:06:58 UTC: when the sandbox was made.
    static let baseline: Double = 1_792_271_218

    static let history = """
    Start-Date: 2026-09-23  17:55:27
    Commandline: apt-get install -yy --no-install-recommends ca-certificates curl gnupg
    Install: curl:arm64 (8.5.0-2ubuntu10.6)
    End-Date: 2026-09-23  17:55:30

    Start-Date: 2026-10-18  09:00:00
    Commandline: apt-get install -y ripgrep jq=1.7.1-3 fd-find:arm64 ./local.deb
    Install: ripgrep:arm64 (14.1.0-1)
    End-Date: 2026-10-18  09:00:05

    Start-Date: 2026-10-19  10:00:00
    Commandline: apt remove -y jq
    End-Date: 2026-10-19  10:00:01

    Start-Date: 2026-10-18  12:00:00
    Commandline: apt install postgresql-client
    End-Date: 2026-10-18  12:00:09
    """

    @Test func aptKeepsWhatWasAskedForSinceTheSandboxWasMadeAndNotRemovedSince() {
        let apt = SandboxChanges.aptRequests(history: Self.history, after: Self.baseline)
        #expect(apt.packages == ["ripgrep", "fd-find", "postgresql-client"])
        #expect(apt.notes == ["./local.deb (a local package file: not captured)"])
    }

    @Test(.tags(.edgeCase))
    func withoutABaselineEveryInstallCounts() {
        let apt = SandboxChanges.aptRequests(history: Self.history, after: nil)
        #expect(apt.packages.first == "ca-certificates")
        #expect(apt.packages.contains("postgresql-client") && !apt.packages.contains("jq"))
    }

    static func probe(_ fields: [String: Any]) -> String {
        var all: [String: Any] = ["baseline": baseline, "aptHistory": history,
                                  "installed": ["ripgrep", "postgresql-client", "curl"]]
        all.merge(fields) { $1 }
        return String(decoding: try! JSONSerialization.data(withJSONObject: all), as: UTF8.self)
    }

    @Test func parsingKeepsOnlyPackagesStillInstalled() throws {
        let changes = try SandboxChanges.parse("Last login: …\n" + Self.probe([
            "python": [["name": "pip", "version": "25.0", "user": false],
                       ["name": "httpie", "version": "3.2.4", "user": true],
                       ["name": "Requests", "version": "2.32.3", "user": false]],
            "npm": [["name": "typescript", "version": "5.9.3", "root": true]],
            "uvTools": ["ruff"], "notes": ["/usr/local/bin/mytool"],
        ]))
        #expect(changes.aptPackages == ["postgresql-client", "ripgrep"])
        #expect(changes.python.map(\.name) == ["Requests", "httpie"])
        #expect(changes.npm.map(\.name) == ["typescript"])
        #expect(changes.uvTools == ["ruff"])
        #expect(changes.notes.contains("/usr/local/bin/mytool (added by hand: not captured)"))
        #expect(changes.summary == "2 apt packages, 2 Python packages, 1 npm package, 1 Python tool")
        #expect(!changes.isEmpty)
    }

    @Test func aProbeErrorOrNoOutputThrows() {
        #expect(throws: SbxError.self) { try SandboxChanges.parse(#"{"error":"python3 is not installed in the sandbox"}"#) }
        #expect(throws: SbxError.self) { try SandboxChanges.parse("sbx: no such sandbox") }
    }

    @Test(arguments: [("msdgc-kiro", "msdgc-kiro-env"), ("My Box_2", "my-box-2-env"), ("a--b", "a-b-env")])
    func kitNames(_ sandbox: String, _ name: String) {
        #expect(SandboxChanges.kitName(for: sandbox) == name)
    }

    @Test func theKitInstallsEachKindAgainWithTheNetworkItNeeds() {
        var changes = SandboxChanges(baseline: Self.baseline)
        changes.aptPackages = ["ripgrep", "postgresql-client"]
        changes.aptHosts = ["ports.ubuntu.com", "apt.postgresql.org"]
        changes.aptFiles = [.init(path: "/etc/apt/sources.list.d/pgdg.list", data: "ZGViIGh0dHA=")]
        changes.python = [.init(name: "httpie", version: "3.2.4", user: true)]
        changes.npm = [.init(name: "@scope/tool", version: "1.0.0", root: false)]
        changes.notes = ["./local.deb (a local package file: not captured)"]
        let spec = changes.kitSpec(name: "box-env", sandbox: "box", agent: "claude",
                                   capturedAt: Date(timeIntervalSince1970: Self.baseline))
        // v3, on its first line: sbx puts no older kit in a sandbox with v3 ones.
        #expect(spec.hasPrefix("# syntax=docker/sandbox-kit:3\n") && spec.contains("\nschemaVersion: \"3\"\nkind: mixin\n"))
        #expect(spec.contains("requires: ['claude']\n"))
        #expect(!spec.contains("permissions:") && !spec.contains("setup:"))
        // What the packages come from is open only while they're installed.
        #expect(spec.contains("""
              - type: com.docker.sandbox/network-policy@1
                config:
                  install:
                    allow:
                      - 'apt.postgresql.org'
                      - 'files.pythonhosted.org'
                      - 'ports.ubuntu.com'
                      - 'pypi.org'
                      - 'registry.npmjs.org'
              - type: com.docker.sandbox/lifecycle@1
                config:
                  install:
                    - command:
            """))
        // A hook sees only the variables it names, and sbx's proxy is the only way out.
        #expect(spec.contains("env: [HTTP_PROXY, HTTPS_PROXY,"))
        #expect(spec.contains("apt-get install -y --no-install-recommends ''ripgrep'' ''postgresql-client''"))
        #expect(spec.contains("printf %s ''ZGViIGh0dHA='' | base64 -d > ''/etc/apt/sources.list.d/pgdg.list''"))
        #expect(spec.contains("pip install --user --break-system-packages ''httpie==3.2.4''"))
        #expect(spec.contains("npm install -g --no-audit --no-fund ''@scope/tool@1.0.0'''\n          user: \"1000\""))
        #expect(spec.contains("#   ./local.deb (a local package file: not captured)"))
        // The sources go in before apt-get update reads them.
        #expect(spec.range(of: "base64 -d")!.lowerBound < spec.range(of: "apt-get update")!.lowerBound)
    }

    @Test(.tags(.edgeCase))
    func nothingAddedStillMakesAValidKit() {
        let spec = SandboxChanges().kitSpec(name: "box-env", sandbox: "box", agent: "shell")
        #expect(spec.contains("schemaVersion: \"3\"") && !spec.contains("capabilities:"))
    }

    // MARK: Network rules

    /// A rule as `sbx policy ls --json` has it.
    static func rule(_ hosts: [String], decision: String = "allow", scope: String = "sandbox:box", origin: String = "scoped",
                     createdVia: String = "added", type: String = "network", actions: [String] = ["net:connect:tcp"],
                     more: [String: Any] = [:]) -> [String: Any] {
        ["id": UUID().uuidString, "scope": scope, "applies_to": scope == "global" ? "all" : scope, "resource_type": type,
         "decision": decision, "resources": hosts, "origin": origin, "layer": "local", "status": "active",
         "provenance": ["created_via": createdVia], "actions": actions].merging(more) { $1 }
    }

    /// What sbx printed on 2026-12-21 for a host allowed on a request.
    @Test func anApprovalAsSbxListsItIsAnAllowedHost() throws {
        let json = """
        { "rules": [ {
              "id": "19afd526-3d91-4360-bb4f-a2a699722c94", "name": "approval:19afd526-3d91-4360-bb4f-a2a699722c94",
              "policy_id": "0db4353e-339c-5180-87c1-cbbccc1cd3c3",
              "scope": "sandbox:box", "applies_to": "sandbox:box", "resource_type": "network", "decision": "allow",
              "resources": [ "developer.apple.com:443" ],
              "origin": "scoped", "layer": "local", "status": "active", "editable": true, "sandbox_id": "box",
              "provenance": { "created_via": "approval" }, "actions": [ "net:connect:tcp" ] } ] }
        """
        #expect(SandboxChanges.networkRules(policy: json) == .init(allowed: ["developer.apple.com:443"]))
    }

    static func policy(_ rules: [[String: Any]]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: ["rules": rules]), as: UTF8.self)
    }

    @Test func onlyTheSandboxsOwnNetworkRulesCount() throws {
        let rules = try #require(SandboxChanges.networkRules(policy: Self.policy([
            Self.rule(["api.anthropic.com:443"], scope: "global", origin: "local", createdVia: "default"),
            Self.rule(["everywhere.com:443"], scope: "global", origin: "local"),
            Self.rule(["from-a-kit.com"], origin: "kit"),
            Self.rule(["from-an-app.com"], createdVia: "provisioned"),
            Self.rule(["the-org.com"], origin: "org"),
            Self.rule(["huggingface.co:443"], createdVia: "approval"),
            Self.rule(["example.com", "*.example.org"]),
            Self.rule(["ads.example.com"], decision: "deny", actions: ["net:connect:tcp", "net:connect:udp"]),
        ])))
        #expect(rules.allowed == ["*.example.org", "example.com", "huggingface.co:443"])
        #expect(rules.blocked == ["ads.example.com"])
        #expect(rules.notes.isEmpty)
    }

    /// Kept as a whole host, a rule for some requests would allow more than was allowed.
    @Test func aRuleAKitCantSayIsANoteNotAHost() throws {
        let rules = try #require(SandboxChanges.networkRules(policy: Self.policy([
            Self.rule(["api.github.com"], more: ["methods": ["GET"], "paths": ["/repos/**"]]),
            Self.rule(["time.example.com:123"], actions: ["net:connect:udp"]),
            Self.rule(["plain.example.com"], more: ["methods": [String]()]),
        ])))
        #expect(rules.allowed == ["plain.example.com"])
        #expect(rules.notes == ["api.github.com (allowed for some HTTP requests only: not captured)",
                                "time.example.com:123 (allowed for UDP: not captured)"])
    }

    @Test(arguments: ["", "unknown command", "{}", "[]"])
    func aPolicyThatCantBeReadIsNil(_ text: String) {
        #expect(SandboxChanges.networkRules(policy: text) == nil)
    }

    @Test func theKitAllowsAndBlocksTheSandboxsHosts() {
        var changes = SandboxChanges()
        #expect(changes.isEmpty)
        changes.add(.init(allowed: ["huggingface.co:443", "pypi.org"], blocked: ["ads.example.com"], notes: ["x"]))
        #expect(!changes.isEmpty && changes.notes == ["x"])
        #expect(changes.summary == "2 allowed hosts, 1 blocked host")
        let spec = changes.kitSpec(name: "box-env", sandbox: "box", agent: "claude")
        #expect(spec.contains("""
              - type: com.docker.sandbox/network-policy@1
                config:
                  runtime:
                    allow:
                      - 'huggingface.co:443'
                      - 'pypi.org'
                    deny:
                      - 'ads.example.com'
            """))
        #expect(!spec.contains("lifecycle@1"))
    }

    // MARK: Keeping again

    @Test func keepingAgainAddsToWhatTheKitHas() throws {
        var kept = SandboxChanges()
        kept.aptPackages = ["ripgrep"]
        kept.npm = [.init(name: "typescript", version: "5.8.0", root: true)]
        kept.allowedHosts = ["a.com", "b.com"]
        // As it's read back from beside the kit.
        kept = try JSONDecoder().decode(SandboxChanges.self, from: JSONEncoder().encode(kept))
        var added = SandboxChanges()
        added.aptPackages = ["jq"]
        added.npm = [.init(name: "typescript", version: "5.9.3", root: true)]
        added.allowedHosts = ["c.com"]
        added.blockedHosts = ["b.com"]
        let all = added.adding(to: kept)
        #expect(all.aptPackages == ["jq", "ripgrep"])
        #expect(all.npm.map(\.version) == ["5.9.3"])
        #expect(all.allowedHosts == ["a.com", "c.com"])
        #expect(all.blockedHosts == ["b.com"])
    }

    // MARK: What sbx says a kit is for

    @Test(arguments: [(#"{"schemaVersion":"2","requires":{"agent":"claude"}}"#, "claude"),
                      (#"{"schemaVersion":"3","requires":["claude"]}"#, "claude"),
                      (#"{"schemaVersion":"3","requires":["jq >= 1.7","codex@1"]}"#, "codex"),
                      (#"{"schemaVersion":"3","requires":["node >= 20"]}"#, nil),
                      (#"{"schemaVersion":"3"}"#, nil)] as [(String, String?)])
    func aKitsAgentIsReadInBothFormats(_ json: String, _ agent: String?) throws {
        #expect(try JSONDecoder().decode(KitInspection.self, from: Data(json.utf8)).requires?.agent == agent)
    }
}
