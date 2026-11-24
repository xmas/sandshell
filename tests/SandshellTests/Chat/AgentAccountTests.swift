import Foundation
import Testing
@testable import Sandshell

/// Who a chat's agent is signed in as (Chat/AgentAccount.swift): Claude Code's
/// `accountInfo`, and Codex's `auth.json`.
struct AgentAccountTests {
    @Test func aSubscriptionSignIn() throws {
        let account = try #require(AgentAccount.claude(["email": "rowan@work.com", "organization": "Acme",
                                                        "subscriptionType": "team", "apiProvider": "firstParty"]))
        #expect(account.summary == "rowan@work.com")
        #expect(account.detail == "rowan@work.com · Acme · Team")
    }

    /// A personal account's organization only repeats its email.
    @Test func aPersonalAccountsOrganizationIsLeftOut() throws {
        let account = try #require(AgentAccount.claude(["email": "me@home.net", "organization": "me@home.net's Organization",
                                                        "subscriptionType": "Claude Ultra"]))
        #expect(account.detail == "me@home.net · Claude Ultra")
    }

    @Test func anAPIKeySaysWhere() throws {
        let account = try #require(AgentAccount.claude(["apiKeySource": "ANTHROPIC_API_KEY", "tokenSource": "none"]))
        #expect(account.summary == "API key (ANTHROPIC_API_KEY)")
        #expect(account.email == nil)
    }

    @Test(arguments: [("bedrock", "Amazon Bedrock"), ("vertex", "Google Vertex AI"), ("gateway", "your company’s gateway")])
    func anotherProvider(provider: String, said: String) throws {
        #expect(try #require(AgentAccount.claude(["apiProvider": .string(provider)])).summary == said)
    }

    /// In a sandbox signed in by sbx's proxy, Claude sees the placeholder token.
    @Test func sbxsProxy() throws {
        #expect(try #require(AgentAccount.claude(["tokenSource": "CLAUDE_CODE_OAUTH_TOKEN"])).summary == "sbx’s credential proxy")
    }

    @Test func nothingSaidIsNoAccount() {
        #expect(AgentAccount.claude([:]) == nil)
        #expect(AgentAccount.claude(.null) == nil)
        #expect(AgentAccount.claude(["apiKeySource": "none", "tokenSource": "none"]) == nil)
    }

    // MARK: Codex

    private func jwt(_ claims: [String: Any]) throws -> String {
        let body = try JSONSerialization.data(withJSONObject: claims).base64EncodedString()
            .replacing("+", with: "-").replacing("/", with: "_").replacing("=", with: "")
        return "e30.\(body).sig"
    }

    @Test func aChatGPTSignIn() throws {
        let token = try jwt(["email": "rowan@home.net", "https://api.openai.com/auth": ["chatgpt_plan_type": "plus"]])
        let file = try JSONSerialization.data(withJSONObject: ["OPENAI_API_KEY": NSNull(), "tokens": ["id_token": token]])
        let account = try #require(AgentAccount.codex(authJSON: file))
        #expect(account.summary == "rowan@home.net")
        #expect(account.detail == "rowan@home.net · Plus · ChatGPT")
    }

    @Test func aCodexAPIKey() throws {
        let file = Data(#"{"OPENAI_API_KEY":"sk-test"}"#.utf8)
        #expect(try #require(AgentAccount.codex(authJSON: file)).summary == "API key")
    }

    @Test func sbxsPlaceholder() throws {
        let file = Data(#"{"OPENAI_API_KEY":"proxy-managed"}"#.utf8)
        #expect(try #require(AgentAccount.codex(authJSON: file)).summary == "sbx’s credential proxy")
    }

    @Test func notAnAuthFile() {
        #expect(AgentAccount.codex(authJSON: Data("nope".utf8)) == nil)
        #expect(AgentAccount.codex(authJSON: Data("{}".utf8)) == nil)
    }

    // MARK: The chooser

    @MainActor @Test func theChooserSaysWhoFirst() {
        let items = ComposerBar.accountMenuItems(AgentAccount(email: "rowan@work.com", organization: "Acme", plan: "team"))
        #expect(items.map(\.title) == ["rowan@work.com", "Acme · team"])
        #expect(items.allSatisfy { !$0.isEnabled })
        #expect(ComposerBar.accountMenuItems(nil).isEmpty)
    }
}
