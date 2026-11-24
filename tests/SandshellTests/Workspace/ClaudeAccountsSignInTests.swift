import Foundation
import Testing
@testable import Sandshell

/// Claude accounts on this Mac (Workspace/WorkspaceConfig.swift `ClaudeAccounts`):
/// who each was last seen as, and the terminal that signs one in.
@Suite(.serialized)
struct ClaudeAccountsSignInTests {
    private let home = URL(filePath: "/Users/me", directoryHint: .isDirectory)

    @Test func eachAccountRemembersWhoItWas() throws {
        let suite = "claude-accounts-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        ClaudeAccounts.seenDefaults = defaults
        defer { ClaudeAccounts.seenDefaults = .standard; defaults.removePersistentDomain(forName: suite) }
        #expect(ClaudeAccounts.seen(nil) == nil)
        ClaudeAccounts.remember("me@home.net", for: nil)
        ClaudeAccounts.remember("me@work.com", for: "work")
        #expect(ClaudeAccounts.seen(nil) == "me@home.net", "this Mac's own")
        #expect(ClaudeAccounts.seen("work") == "me@work.com")
        #expect(ClaudeAccounts.seen("personal") == nil)
    }

    @Test func signingInAnAccountUsesItsFolder() {
        let script = ClaudeAccounts.signInScript(account: "work", home: home)
        let lines = script.split(separator: "\n").map(String.init)
        #expect(lines.first == "#!/bin/bash")
        #expect(lines.contains("export CLAUDE_CONFIG_DIR=/Users/me/.sandshell/claude-accounts/work/.claude"))
        #expect(script.contains("Type /login"))
        #expect(lines.last == #"exec "${SHELL:-/bin/zsh}" -lc claude"#)
    }

    @Test func signingInThisMacsUsesItsOwn() {
        #expect(!ClaudeAccounts.signInScript(account: nil, home: home).contains("CLAUDE_CONFIG_DIR"))
    }
}
