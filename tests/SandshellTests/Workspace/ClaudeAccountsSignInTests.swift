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

    @Test func signingInThisMacsUsesItsOwn() {
        #expect(!ClaudeAccounts.signInScript(account: nil, home: home).contains("CLAUDE_CONFIG_DIR"))
    }

    /// Run as written, quoting and all, with stand-ins for `claude`, the login shell and `sbx`.
    @Test(arguments: [true, false])
    func theMacScriptSignsTheAccountIn(hasAuthCommand: Bool) throws {
        let bench = try Bench(hasAuthCommand: hasAuthCommand)
        defer { bench.remove() }
        let out = try bench.run(ClaudeAccounts.signInScript(account: "work", home: bench.folder))
        let config = bench.folder.appending(path: ".sandshell/claude-accounts/work/.claude").path(percentEncoded: false)
        if hasAuthCommand {
            #expect(out.contains("claude [auth login] \(config)"))
            #expect(out.contains("claude [auth status --text] \(config)"))
            #expect(out.contains("Signed in. You can close this window."))
            #expect(!out.contains("claude [] "), "Claude Code itself (theme, folder trust) never opens")
        } else {
            #expect(out.contains("Type /login") && out.contains("claude [] \(config)"), "an older Claude opens, for /login")
        }
    }

    @Test func theSandboxScriptSignsInInsideIt() throws {
        let bench = try Bench(hasAuthCommand: true)
        defer { bench.remove() }
        let out = try bench.run(ClaudeAccounts.signInScript(sandbox: "proj-claude", home: URL(filePath: "/Users/me"),
                                                            sbxPath: bench.tool("sbx")))
        #expect(out.contains("sbx [exec -it proj-claude]"))
        #expect(out.contains("claude [auth login] /Users/me/.claude"))
        #expect(out.contains("for all your sandboxes"))
    }

    @Test func aSignInThatFailsSaysSo() throws {
        let bench = try Bench(hasAuthCommand: true, loginFails: true)
        defer { bench.remove() }
        let out = try bench.run(ClaudeAccounts.signInScript(account: nil, home: bench.folder))
        #expect(out.contains("did not sign you in") && !out.contains("Signed in."))
    }

    /// A scratch folder with stand-ins that say how they were called: nothing
    /// here can reach the real `claude` or `sbx`.
    private struct Bench {
        let folder: URL

        init(hasAuthCommand: Bool, loginFails: Bool = false) throws {
            folder = URL.temporaryDirectory.appending(path: "sign-in-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder.appending(path: "bin"), withIntermediateDirectories: true)
            try write("claude", """
                #!/bin/bash
                if [ "$*" = "auth --help" ]; then \(hasAuthCommand ? "echo 'Manage authentication'" : "echo 'Usage: claude'"); exit; fi
                echo "claude [$*] $CLAUDE_CONFIG_DIR"
                [ "$*" = "auth login" ] && exit \(loginFails ? 1 : 0)
                exit 0
                """)
            try write("shell", "#!/bin/bash\n[ \"$1\" = -lc ] && exec /bin/bash -c \"$2\"\n")
            try write("sbx", "#!/bin/bash\necho \"sbx [$1 $2 $3]\"\nshift 3\nexec \"$@\"\n")
        }

        func tool(_ name: String) -> String { folder.appending(path: "bin/\(name)").path(percentEncoded: false) }

        private func write(_ name: String, _ body: String) throws {
            try body.write(toFile: tool(name), atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool(name))
        }

        func run(_ script: String) throws -> String {
            let process = Process(), out = Pipe()
            process.executableURL = URL(filePath: "/bin/bash")
            process.arguments = ["-c", script]
            let folder = folder.path(percentEncoded: false)
            process.environment = ["PATH": "\(folder)bin:/usr/bin:/bin", "HOME": folder, "SHELL": tool("shell")]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = out
            process.standardError = out
            try process.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: data, as: UTF8.self)
        }

        func remove() { try? FileManager.default.removeItem(at: folder) }
    }
}

/// When Claude refuses its sign-in: telling that from a reply, and what to say.
struct ClaudeSignInTests {
    @Test(arguments: [
        ("Failed to authenticate. API Error: 401 OAuth access token is invalid.", true),
        ("Not logged in · Please run /login\n", true),
        ("Invalid API key · Fix external API key", true),
        ("The server says “Failed to authenticate”: its token is wrong.", false),
        ("Failed to authenticate is what the login test expects. " + String(repeating: "More about it. ", count: 40), false),
        ("", false),
    ])
    func knowsARefusal(reply: String, expected: Bool) { #expect(ClaudeSignIn.isRefusal(reply) == expected) }

    private static let refused = "Failed to authenticate. API Error: 401 OAuth access token is invalid."

    @Test func aSandboxsIsEverySandboxs() {
        let help = ClaudeSignIn.sandbox(name: "proj-claude", account: nil).help(refusal: Self.refused)
        #expect(help.offersSignIn)
        #expect(help.detail.contains("proj-claude") && help.detail.contains("for all"))
    }

    @Test func anAccountCantSignInInASandbox() {
        let help = ClaudeSignIn.sandbox(name: "proj-claude", account: "work").help(refusal: Self.refused)
        #expect(!help.offersSignIn, "it would replace every sandbox's")
        #expect(help.detail.contains("work"))
    }

    @Test func aRefusedKeyWantsANewKey() {
        let help = ClaudeSignIn.sandbox(name: "proj-claude", account: nil).help(refusal: "Invalid API key · Fix external API key")
        #expect(!help.offersSignIn && help.detail.contains("sbx secret set anthropic"))
    }

    @Test func onTheMacItsTheAccounts() {
        #expect(ClaudeSignIn.mac(account: "work").help(refusal: Self.refused).detail.contains("“work”"))
        #expect(ClaudeSignIn.mac(account: nil).help(refusal: Self.refused).offersSignIn)
    }

    #if DEBUG
    @Test @MainActor func aChatThatEndsWithOneWaitsForYou() {
        let chat = ChatSession(title: "Claude", containerName: "proj-claude", workdir: "/nonexistent/work", home: "/nonexistent/home")
        func say(_ text: String, _ id: String) {
            chat.debugApply(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": .string(text)],
                             "messageId": .string(id)])
        }
        say("All done.", "m1")
        chat.debugNoticeSignInRefusal()
        #expect(chat.signInHelp == nil && chat.waitingFor == nil)
        say(Self.refused, "m2")
        chat.debugNoticeSignInRefusal()
        #expect(chat.signInHelp?.offersSignIn == true)
        #expect(chat.waitingFor == "you to sign in", "the sidebar says so, not Finished")
    }
    #endif
}

/// Who a sandbox's Claude Code says it's signed in as (`claude auth status`,
/// asked through `sbx exec`): the sidebar names sbx's sign-in by it.
struct ClaudeAuthStatusTests {
    @Test("A signed-in account's email is read from claude auth status")
    func readsTheEmail() {
        let output = """
        {
          "loggedIn": true,
          "authMethod": "claude.ai",
          "email": "me@home.net",
          "orgName": "me@home.net's Organization",
          "subscriptionType": "max"
        }
        """
        #expect(ClaudeAccounts.email(fromAuthStatus: output) == "me@home.net")
    }

    @Test("Nothing when it isn't signed in, says no email, or isn't JSON", arguments: [
        #"{"loggedIn": false, "email": "me@home.net"}"#,
        #"{"loggedIn": true, "authMethod": "api_key"}"#,
        #"{"loggedIn": true, "email": ""}"#,
        "Not logged in. Run claude auth login.",
        "",
    ])
    func nothingToName(output: String) {
        #expect(ClaudeAccounts.email(fromAuthStatus: output) == nil)
    }

    @Test("A line before the JSON (a warning) doesn't hide it")
    func skipsWhatComesBefore() {
        #expect(ClaudeAccounts.email(fromAuthStatus: "warning: something\n{\"loggedIn\": true, \"email\": \"a@b.co\"}") == "a@b.co")
    }
}
