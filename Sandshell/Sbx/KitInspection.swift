import Foundation

/// What `sbx kit inspect <ref> --json` tells us about a kit (schema v1 or v2;
/// every field optional so a newer spec can't break decoding).
struct KitInspection: Decodable {
    var schemaVersion: String?
    var name: String?
    var displayName: String?
    var description: String?
    var permissions: Permissions?
    var caps: Permissions?           // schema v1 spelling
    var ports: [Port]?
    var agentInstructions: AgentInstructions?
    /// `sandbox` (defines an agent; the create positional) or `mixin` (`--kit`).
    var kind: String?
    var sandbox: SandboxSpec?
    /// A mixin made for one agent only (v2's `requires: { agent: claude }`,
    /// v3's `requires: ["claude"]`).
    var requires: Requires?
    struct Requires: Decodable {
        var agent: String?

        init(agent: String?) { self.agent = agent }
        init(from decoder: Decoder) throws {
            if let names = try? decoder.singleValueContainer().decode([String].self) {
                // `name` or `name >= 1.2`; the rest are tools, not agents.
                agent = names.map { String($0.prefix { !" @<>=~^".contains($0) }) }
                    .first { AgentKind(rawValue: $0).isBuiltin }
            } else {
                agent = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(String.self, forKey: .agent)
            }
        }
        private enum CodingKeys: String, CodingKey { case agent }
    }

    struct SandboxSpec: Decodable { var image: String?; var entrypoint: [String]? }
    struct Permissions: Decodable {
        struct Network: Decodable { var allow: [String]?; var deny: [String]? }
        var network: Network?
    }
    struct Port: Decodable {
        var container: Int?
        var proto: String?
        var name: String?
        enum CodingKeys: String, CodingKey { case container, name, proto = "protocol" }
    }
    struct AgentInstructions: Decodable { var content: String? }

    var title: String? { displayName ?? name }
    /// A v1/v2 kit: sbx won't compose it with the v3 kits every agent is now.
    var isLegacy: Bool { schemaVersion.map { $0 != "3" } ?? false }
}
