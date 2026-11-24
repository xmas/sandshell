import Foundation

/// Who a chat's agent is signed in as: for Claude, what Claude Code itself
/// says (`accountInfo`, through Sandshell's wrapper); for Codex, the Codex
/// sign-in it runs with (`auth.json`). Shown at the top of the composer's
/// chooser and in its readout, so a work login is never a surprise.
struct AgentAccount: Equatable, Sendable {
    /// The account's email (a subscription sign-in), when there is one.
    var email: String?
    var organization: String?
    /// "Max", "Team", "Plus"… as the service names it.
    var plan: String?
    /// How it's signed in when that's not an email: "API key", "Amazon Bedrock",
    /// "sbx's credential proxy"…
    var how: String?

    /// In a line: the email, else how.
    var summary: String { email ?? how ?? "Signed in" }

    /// Everything known: "rowan@work.com · Acme · Team".
    var detail: String {
        [email, organization, plan.map(Self.capitalized), email == nil ? nil : how].compactMap { $0 }
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private static func capitalized(_ s: String) -> String { s.prefix(1).uppercased() + s.dropFirst() }

    // MARK: Claude

    /// Claude Code's `accountInfo` (the SDK's `AccountInfo`): nil when it says nothing.
    static func claude(_ v: JSONValue) -> AgentAccount? {
        guard case .object = v else { return nil }
        func text(_ key: String) -> String? { v[key]?.string.flatMap { $0.isEmpty ? nil : $0 } }
        let provider: String? = switch text("apiProvider") {
        case "bedrock", "anthropicAws": "Amazon Bedrock"
        case "vertex", "anthropicGoogleCloud": "Google Vertex AI"
        case "foundry": "Microsoft Foundry"
        case "gateway": "your company’s gateway"
        case "mantle": "Mantle"
        default: nil
        }
        var how = provider
        if how == nil, let source = text("apiKeySource"), source != "none" { how = "API key (\(source))" }
        if how == nil, let source = text("tokenSource"), source != "none" {
            how = source == "CLAUDE_CODE_OAUTH_TOKEN" ? "sbx’s credential proxy" : "sign-in token (\(source))"
        }
        // A personal account's organization is "<email>'s Organization": nothing more to say.
        let organization = text("organization").flatMap { org in
            text("email").map { org.hasPrefix($0) && org.hasSuffix("Organization") } == true ? nil : org
        }
        let account = AgentAccount(email: text("email"), organization: organization,
                                   plan: text("subscriptionType"), how: how)
        return account.email == nil && account.how == nil && account.organization == nil ? nil : account
    }

    // MARK: Codex

    /// Codex's sign-in, from its `auth.json`: a ChatGPT sign-in (its id token's
    /// email and plan), an API key, or sbx's placeholder (its proxy signs in).
    static func codex(authJSON data: Data) -> AgentAccount? {
        guard let auth = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let key = auth["OPENAI_API_KEY"] as? String
        if key == "proxy-managed" { return AgentAccount(how: "sbx’s credential proxy") }
        if let token = (auth["tokens"] as? [String: Any])?["id_token"] as? String, let claims = jwtClaims(token) {
            let openai = claims["https://api.openai.com/auth"] as? [String: Any]
            let email = claims["email"] as? String
            let plan = openai?["chatgpt_plan_type"] as? String
            if email != nil || plan != nil { return AgentAccount(email: email, plan: plan, how: "ChatGPT") }
        }
        if let key, !key.isEmpty { return AgentAccount(how: "API key") }
        return nil
    }

    /// A JWT's claims (its middle part), unverified: only shown, never trusted.
    static func jwtClaims(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var b64 = parts[1].replacing("-", with: "+").replacing("_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: String(b64)) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}
