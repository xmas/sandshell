import Foundation
import Testing
@testable import Sandshell

// Tests for `KitRef` and `KitStore` (Sbx/KitStore.swift).
//
// The registry half of `KitStore` (`all`, `add`, `remove`, `update`,
// `setDefault`, the `seed…IfNeeded` steps, `defaults`, `defaultSandshellRefs`,
// `learn`) reads and writes `UserDefaults.standard` directly, and the test host
// is the real app (bundle id `com.xmas.sandshell`), so those would touch the
// user's own registry; they are not tested here. `requiredAgent` and
// `kits(_:for:)` are only exercised with refs that `KitStore` knows up front,
// which return before any `UserDefaults` or `AgentProfileStore` lookup.

extension Tag {
    /// Boundary cases for kit refs (fileprivate so it can't clash with other suites' tags).
    @Tag fileprivate static var kitStoreEdgeCase: Self
}

/// Fixtures and helpers shared by the suites in this file.
fileprivate enum KitStoreFixture {
    static func decode(_ json: String) throws -> KitRef {
        try JSONDecoder().decode(KitRef.self, from: Data(json.utf8))
    }

    /// The top-level keys `KitRef` writes when encoded.
    static func encodedKeys(of kit: KitRef) throws -> Set<String> {
        let data = try JSONEncoder().encode(kit)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        return Set(object.keys)
    }

    /// Refs `KitStore.requiredAgent` answers without consulting stored state.
    static let knownRefs = ["docker.io/sbx/code-server:latest", "sandshell-claude", "sandshell-codex"]

    /// Every kit in the built-in catalogs. Computed rather than stored, and tests
    /// are parameterized over `builtInRefs`, so nothing here needs `KitRef: Sendable`.
    static var builtInKits: [KitRef] { KitStore.sandshellKits + KitStore.officialKits }
    static var builtInRefs: [String] { builtInKits.map(\.ref) }

    /// Each built-in ref, paired with whether it is one of Sandshell's own kits.
    static var builtInMembership: [(String, Bool)] {
        KitStore.sandshellKits.map { ($0.ref, true) } + KitStore.officialKits.map { ($0.ref, false) }
    }

    static func builtInKit(_ ref: String, sourceLocation: SourceLocation = #_sourceLocation) throws -> KitRef {
        let kit = builtInKits.first { $0.ref == ref }
        return try #require(kit, "\(ref) should be in a built-in catalog", sourceLocation: sourceLocation)
    }

    static func roundTripped(_ kit: KitRef) throws -> KitRef {
        try JSONDecoder().decode(KitRef.self, from: JSONEncoder().encode(kit))
    }
}

// MARK: - KitRef

struct KitStoreKitRefTests {
    @Test("A new KitRef has no metadata and is not a default")
    func initializerDefaults() {
        let kit = KitRef(ref: "/Users/dev/kits/my-kit")
        #expect(kit.ref == "/Users/dev/kits/my-kit")
        #expect(kit.displayName == nil)
        #expect(kit.summary == nil)
        #expect(kit.isDefault == false)
    }

    @Test("The identity of a KitRef is its reference")
    func idIsRef() {
        let kit = KitRef(ref: "docker.io/sbx/github-ssh:latest", displayName: "GitHub SSH", summary: "Keys", isDefault: true)
        #expect(kit.id == "docker.io/sbx/github-ssh:latest")
    }

    @Test("The title is the display name, else the last path or ref component", arguments: [
        ("/Users/dev/kits/my-kit", nil, "my-kit"),
        ("/tmp/scratch///", nil, "scratch"),
        ("docker.io/sbx/git-ssh-sign:latest", nil, "git-ssh-sign:latest"),
        ("sandshell-claude", nil, "sandshell-claude"),
        ("kits/archive.zip", "", "archive.zip"),
        ("docker.io/sbx/kit", "My Kit", "My Kit"),
        ("/Users/dev/kits/my-kit", "Spec Name", "Spec Name"),
    ] as [(String, String?, String)])
    func titleFallsBackToLeaf(ref: String, displayName: String?, expected: String) {
        let kit = KitRef(ref: ref, displayName: displayName)
        #expect(kit.title == expected)
    }

    @Test("Degenerate refs still produce a title", .tags(.kitStoreEdgeCase), arguments: [
        ("/", nil, "/"),
        ("", nil, ""),
        ("", "Named", "Named"),
    ] as [(String, String?, String)])
    func titleOfDegenerateRefs(ref: String, displayName: String?, expected: String) {
        let kit = KitRef(ref: ref, displayName: displayName)
        #expect(kit.title == expected)
    }

    @Test("Equal values are equal and hash alike")
    func equalValuesHashAlike() {
        let a = KitRef(ref: "/k", displayName: "K", summary: "S", isDefault: true)
        let b = KitRef(ref: "/k", displayName: "K", summary: "S", isDefault: true)
        #expect(a == b)
        #expect(a.hashValue == b.hashValue)
    }

    @Test("Two entries for one ref with different flags share an id but are not equal")
    func sameRefDifferentFlagIsNotEqual() {
        let plain = KitRef(ref: "/k")
        let flagged = KitRef(ref: "/k", isDefault: true)
        #expect(plain.id == flagged.id)
        #expect(plain != flagged)
    }
}

// MARK: - KitRef coding

struct KitStoreKitRefCodingTests {
    @Test("Decoding reads every field")
    func decodesAllFields() throws {
        let kit = try KitStoreFixture.decode(#"{"ref":"/k","displayName":"D","summary":"S","isDefault":true}"#)
        #expect(kit == KitRef(ref: "/k", displayName: "D", summary: "S", isDefault: true))
    }

    @Test("A registry entry saved before the default flag existed decodes as not a default")
    func missingFlagDecodesAsFalse() throws {
        let kit = try KitStoreFixture.decode(#"{"ref":"/k"}"#)
        #expect(kit.isDefault == false)
        #expect(kit.displayName == nil)
        #expect(kit.summary == nil)
    }

    @Test("Explicit nulls decode as missing values", .tags(.kitStoreEdgeCase))
    func nullsDecodeAsMissing() throws {
        let kit = try KitStoreFixture.decode(#"{"ref":"/k","displayName":null,"summary":null,"isDefault":null}"#)
        #expect(kit == KitRef(ref: "/k"))
    }

    @Test("Unknown keys are ignored, and the id always comes from the ref", .tags(.kitStoreEdgeCase))
    func unknownKeysIgnored() throws {
        let kit = try KitStoreFixture.decode(#"{"ref":"/k","id":"other","unknown":1}"#)
        #expect(kit.id == "/k")
        #expect(kit == KitRef(ref: "/k"))
    }

    @Test("An entry without a ref fails to decode")
    func missingRefThrows() throws {
        let error = try #require(throws: DecodingError.self) {
            try KitStoreFixture.decode(#"{"displayName":"D","isDefault":true}"#)
        }
        guard case .keyNotFound(let key, _) = error else {
            Issue.record("Expected keyNotFound, got \(error)")
            return
        }
        #expect(key.stringValue == "ref")
    }

    @Test("A null ref fails to decode", .tags(.kitStoreEdgeCase))
    func nullRefThrows() throws {
        let error = try #require(throws: DecodingError.self) {
            try KitStoreFixture.decode(#"{"ref":null}"#)
        }
        guard case .valueNotFound = error else {
            Issue.record("Expected valueNotFound, got \(error)")
            return
        }
    }

    @Test("A default flag of the wrong type fails to decode", .tags(.kitStoreEdgeCase))
    func wrongFlagTypeThrows() throws {
        let error = try #require(throws: DecodingError.self) {
            try KitStoreFixture.decode(#"{"ref":"/k","isDefault":"yes"}"#)
        }
        guard case .typeMismatch(_, let context) = error else {
            Issue.record("Expected typeMismatch, got \(error)")
            return
        }
        #expect(context.codingPath.last?.stringValue == "isDefault")
    }

    @Test("Encoding omits missing metadata but always writes the default flag")
    func encodingOmitsNilMetadata() throws {
        let keys = try KitStoreFixture.encodedKeys(of: KitRef(ref: "/k"))
        #expect(keys == ["ref", "isDefault"])
    }

    @Test("Encoding writes every field that has a value")
    func encodingWritesAllFields() throws {
        let keys = try KitStoreFixture.encodedKeys(of: KitRef(ref: "/k", displayName: "D", summary: "S", isDefault: true))
        #expect(keys == ["ref", "displayName", "summary", "isDefault"])
    }

    @Test("Every built-in catalog entry survives an encode/decode round trip", arguments: KitStoreFixture.builtInRefs)
    func builtInKitRoundTrips(ref: String) throws {
        let kit = try KitStoreFixture.builtInKit(ref)
        let decoded = try KitStoreFixture.roundTripped(kit)
        #expect(decoded == kit)
    }

    @Test("A bare entry survives an encode/decode round trip")
    func bareKitRoundTrips() throws {
        let kit = KitRef(ref: "/k")
        let decoded = try KitStoreFixture.roundTripped(kit)
        #expect(decoded == kit)
    }
}

// MARK: - Built-in catalogs

struct KitStoreCatalogTests {
    @Test("Sandshell's own kits are the Claude and Codex chat kits, in that order")
    func sandshellKitRefs() {
        #expect(KitStore.sandshellKits.map(\.ref) == ["sandshell-claude", "sandshell-codex"])
    }

    @Test("The official kits are the three docker.io kits, in that order")
    func officialKitRefs() {
        #expect(KitStore.officialKits.map(\.ref) == [
            "docker.io/sbx/git-ssh-sign:latest",
            "docker.io/sbx/github-ssh:latest",
            "docker.io/sbx/code-server:latest",
        ])
    }

    @Test("Every built-in kit but code-server is a default; each has a display name and summary, and is titled by it",
          arguments: KitStoreFixture.builtInRefs)
    func builtInKitIsDescribedDefault(ref: String) throws {
        let kit = try KitStoreFixture.builtInKit(ref)
        #expect(kit.isDefault == (ref != KitStore.codeServerRef), "only code-server (minutes to install) is off by default")
        #expect(kit.displayName?.isEmpty == false, "a built-in kit needs a display name")
        #expect(kit.summary?.isEmpty == false, "a built-in kit needs a summary")
        #expect(kit.title == kit.displayName, "a built-in kit is titled by its display name")
    }

    @Test("The official kits come from docker.io, a source sbx allows without configuration",
          arguments: KitStore.officialKits.map(\.ref))
    func officialDefaultUsesAllowedSource(ref: String) {
        #expect(ref.hasPrefix("docker.io/"))
    }

    @Test("No ref appears twice across the built-in catalogs")
    func builtInRefsAreUnique() {
        let refs = KitStoreFixture.builtInRefs
        #expect(Set(refs).count == refs.count, "each built-in ref should appear once in \(refs)")
    }

    @Test("Sandshell's kits are recognized as Sandshell kits; the official kits are not",
          arguments: KitStoreFixture.builtInMembership)
    func catalogMembership(ref: String, isSandshellKit: Bool) {
        #expect(KitStore.isSandshellKit(ref) == isSandshellKit)
    }
}

// MARK: - Recognizing and resolving Sandshell's kits

struct KitStoreSandshellKitTests {
    /// One left out was never there to download, and every Mac built them all.
    @Test func everyBundledKitIsPublished() throws {
        let repo = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let workflow = try String(contentsOf: repo.appending(path: "scripts/kits-repo/publish.yml"), encoding: .utf8)
        let list = try #require(workflow.firstMatch(of: /kit: \[([^\]]+)\]/)).output.1
        let published = Set(list.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
        #expect(published == Set(KitStore.bundledKitNames))
        let kits = try FileManager.default.contentsOfDirectory(at: repo.appending(path: "kits"), includingPropertiesForKeys: nil)
            .filter { FileManager.default.fileExists(atPath: $0.appending(path: "spec.yaml").path(percentEncoded: false)) }
        #expect(published == Set(kits.map(\.lastPathComponent)))
    }

    /// The builder's network rules may not allow a package mirror: a kit that
    /// needed one couldn't be made on a Mac that builds it.
    @Test(arguments: KitStore.bundledKitNames)
    func aBundledKitBuildsWithoutAPackageMirror(kit: String) throws {
        let repo = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let dockerfile = try String(contentsOf: repo.appending(path: "kits/\(kit)/Dockerfile"), encoding: .utf8)
        let steps = dockerfile.split(separator: "\n").filter { !$0.hasPrefix("#") }.joined(separator: "\n")
        #expect(!steps.contains("apt-get") && !steps.contains("apk add"))
    }

    @Test func aKitThatIsntPublishedLeavesTheOthersToDownload() async {
        let found = await KitStore.published(["sandshell-claude", "beads", "berg"]) { $0 != "beads" }
        #expect(found == ["sandshell-claude", "berg"])
        #expect(await KitStore.published(["beads"]) { _ in false }.isEmpty)
    }

    @Test("A Sandshell kit is recognized by name or by a path ending in /kits/<name>", arguments: [
        "sandshell-claude",
        "sandshell-codex",
        "/Applications/Sandshell.app/Contents/Resources/kits/sandshell-claude",
        "/Users/dev/Code/xmas-sandshell/kits/sandshell-codex",
        "/kits/sandshell-claude",
    ])
    func recognizedSandshellKits(ref: String) {
        #expect(KitStore.isSandshellKit(ref))
    }

    @Test("Other refs, near misses included, are not Sandshell kits", .tags(.kitStoreEdgeCase), arguments: [
        "",
        "sandshell-gemini",
        "Sandshell-Claude",
        " sandshell-claude",
        "sandshell-claude-extra",
        "/Users/dev/kits/sandshell-claude-extra",
        "/Users/dev/mykits/sandshell-claude",
        "/Users/dev/sandshell-claude",
        "docker.io/sbx/git-ssh-sign:latest",
    ])
    func unrecognizedRefs(ref: String) {
        #expect(KitStore.isSandshellKit(ref) == false)
    }

    @Test("Anything but a bare Sandshell kit name is passed to sbx unchanged", arguments: [
        "docker.io/sbx/github-ssh:latest",
        "/Users/dev/kits/my-kit",
        "/Users/dev/kits/archive.zip",
        "sandshell-gemini",
        "Sandshell-Claude",
        "",
        // A path to a copy is already a path: only the bare name is resolved.
        "/Users/dev/Code/xmas-sandshell/kits/sandshell-claude",
    ])
    func otherRefsResolveToThemselves(ref: String) {
        #expect(KitStore.resolve(ref) == ref)
    }

    @Test("A Sandshell kit name resolves to the app's bundled copy, which is still recognized", arguments: [
        "sandshell-claude",
        "sandshell-codex",
    ])
    func sandshellKitResolvesToBundledCopy(ref: String) throws {
        // The test host is the app, which ships kits/ in its resources; a missing
        // folder is a packaging regression, not a case to tolerate.
        let base = try #require(SbxCommand.bundledKits, "The host app should bundle a kits folder")
        let resolved = KitStore.resolve(ref)
        #expect(resolved == base.appendingPathComponent(ref).path)
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: resolved, isDirectory: &isDirectory)
        #expect(exists, "The bundled kit should exist at \(resolved)")
        #expect(isDirectory.boolValue, "The bundled kit should be a directory")
        #expect(KitStore.isSandshellKit(resolved), "The resolved ref should still count as a Sandshell kit")
    }
}

// MARK: - Sandshell kit generations

/// A sandbox's create signature as `WorkspaceController.configSignature` writes
/// it, with Sandshell's own kit at `generation` (nil: no line for it).
private func signature(claudeKitAt generation: Int?, version: String? = KitStore.sandshellKitVersion,
                       mounts: String = "/Users/dev/app:rw") -> String {
    mounts + "\n--kits--\n" + "docker.io/sbx/github-ssh:latest"
        + (generation.map { "\nsandshell-claude@\($0)" + (version.map { "+\($0)" } ?? "") } ?? "")
        + "\n--image--\n"
}

struct KitStoreGenerationTests {
    @Test("The generation a sandbox was made with is read from its signature", arguments: [
        (signature(claudeKitAt: 4), 4),
        (signature(claudeKitAt: 12), 12),
        (signature(claudeKitAt: nil), 0),
        ("", 0),
    ])
    func appliedGeneration(applied: String, expected: Int) {
        #expect(KitStore.appliedGeneration(of: "sandshell-claude", in: applied) == expected)
    }

    @Test("The required generation is never newer than the current one")
    func requiredIsNotNewer() {
        #expect(KitStore.sandshellKitRequiredGeneration <= KitStore.sandshellKitGeneration)
    }

    @Test("Only a sandbox older than the required generation is rebuilt without asking", arguments: [
        (nil as Int?, true),
        (3, true),
        (KitStore.sandshellKitRequiredGeneration, false),
        (KitStore.sandshellKitGeneration, false),
    ])
    func olderThanRequired(generation: Int?, forced: Bool) {
        let applied = signature(claudeKitAt: generation)
        #expect(KitStore.hasOwnKit(["sandshell-claude"], olderThan: KitStore.sandshellKitRequiredGeneration, in: applied) == forced)
    }

    @Test("A sandbox one generation behind is only a kit update: nothing else differs")
    func kitUpdateOnly() {
        let behind = KitStore.sandshellKitGeneration - 1
        let applied = signature(claudeKitAt: behind)
        #expect(KitStore.hasOwnKit(["sandshell-claude"], olderThan: KitStore.sandshellKitGeneration, in: applied))
        #expect(KitStore.atCurrentGeneration(applied, kits: ["sandshell-claude"])
                == signature(claudeKitAt: KitStore.sandshellKitGeneration))
    }

    @Test("A sandbox behind whose mounts also changed is not only a kit update")
    func kitUpdateAndMounts() {
        let applied = signature(claudeKitAt: KitStore.sandshellKitGeneration - 1, mounts: "/Users/dev/old:ro")
        #expect(KitStore.atCurrentGeneration(applied, kits: ["sandshell-claude"])
                != signature(claudeKitAt: KitStore.sandshellKitGeneration))
    }

    @Test("The Sandshell version a sandbox's kit came from is read from its signature", arguments: [
        (signature(claudeKitAt: 5, version: "0.2.71"), "0.2.71" as String?),
        (signature(claudeKitAt: 5, version: nil), nil),
        (signature(claudeKitAt: nil), nil),
    ])
    func appliedVersion(applied: String, expected: String?) {
        #expect(KitStore.appliedVersion(of: "sandshell-claude", in: applied) == expected)
        #expect(KitStore.appliedGeneration(of: "sandshell-claude", in: applied) == (applied.contains("@5") ? 5 : 0))
    }

    @Test("A sandbox made by another Sandshell version is behind, at the same generation", arguments: [
        ("0.0.1" as String?, true),
        (nil, true),
        (KitStore.sandshellKitVersion, false),
    ])
    func behindByVersion(version: String?, behind: Bool) {
        let applied = signature(claudeKitAt: KitStore.sandshellKitGeneration, version: version)
        #expect(KitStore.hasOwnKitBehind(["sandshell-claude"], in: applied) == behind)
        #expect(!KitStore.hasOwnKit(["sandshell-claude"], olderThan: KitStore.sandshellKitGeneration, in: applied))
        // Only a kit update: asked about, not a mounts change.
        #expect(KitStore.atCurrentGeneration(applied, kits: ["sandshell-claude"])
                == signature(claudeKitAt: KitStore.sandshellKitGeneration))
    }

    @Test("The rebuild question says what's new: the generation's change, else the version")
    func kitUpdateNote() {
        let oldGeneration = signature(claudeKitAt: KitStore.sandshellKitGeneration - 1, version: nil)
        #expect(KitStore.kitUpdateNote(kits: ["sandshell-claude"], applied: oldGeneration).contains(KitStore.sandshellKitChange))
        let oldVersion = signature(claudeKitAt: KitStore.sandshellKitGeneration, version: "0.0.1")
        let note = KitStore.kitUpdateNote(kits: ["sandshell-claude"], applied: oldVersion)
        #expect(note.contains("Sandshell 0.0.1"))
        #expect(note.contains(KitStore.sandshellKitVersion))
    }

    @Test("A signature without the kit's line is left as it is")
    func atCurrentGenerationWithoutLine() {
        let applied = signature(claudeKitAt: nil)
        #expect(KitStore.atCurrentGeneration(applied, kits: ["sandshell-claude"]) == applied)
    }
}

// MARK: - Agent requirements

struct KitStoreAgentRequirementTests {
    @Test("Kits known up front report their agent without any lookup", arguments: [
        ("docker.io/sbx/code-server:latest", "claude"),
        ("sandshell-claude", "claude"),
        ("sandshell-codex", "codex"),
    ])
    func knownRequirements(ref: String, agent: String) throws {
        let required = try #require(KitStore.requiredAgent(ref), "\(ref)'s requirement should be known")
        #expect(required == agent)
    }

    @Test("Only kits made for the sandbox's agent are kept, in their original order", arguments: [
        ("claude", ["docker.io/sbx/code-server:latest", "sandshell-claude"]),
        ("codex", ["sandshell-codex"]),
        ("gemini", []),
        ("shell", []),
    ] as [(String, [String])])
    func kitsFilteredByAgent(agent: String, expected: [String]) {
        let kept = KitStore.kits(KitStoreFixture.knownRefs, for: AgentKind(rawValue: agent))
        #expect(kept == expected)
    }

    @Test("Agent names are matched exactly, so a differently cased agent takes none of them", .tags(.kitStoreEdgeCase))
    func agentMatchIsCaseSensitive() {
        let kept = KitStore.kits(KitStoreFixture.knownRefs, for: AgentKind(rawValue: "Claude"))
        #expect(kept.isEmpty)
    }

    @Test("No refs in means no refs out", .tags(.kitStoreEdgeCase))
    func emptyInput() {
        #expect(KitStore.kits([], for: .claude).isEmpty)
    }

    @Test("An inspected kit is cached with its kind: an agent kit can be told from a mixin made for that agent",
          arguments: [("sandbox", "droid", nil, "sandbox:droid"), ("mixin", nil, "claude", "mixin:claude"),
                      ("mixin", nil, nil, "mixin:"), (nil, "x", nil, "mixin:")] as [(String?, String?, String?, String)])
    func requirementEntry(kind: String?, name: String?, requires: String?, entry: String) {
        var info = KitInspection()
        info.kind = kind
        info.name = name
        info.requires = requires.map { KitInspection.Requires(agent: $0) }
        #expect(KitStore.requirementEntry(info) == entry)
    }

    @Test("An agent's own create reference is never also a --kit")
    func ownCreateReferenceDropped() {
        #expect(KitStore.kits(["claude", "sandshell-claude"], for: .claude) == ["sandshell-claude"])
    }

    @Test("Duplicate refs are kept, not collapsed", .tags(.kitStoreEdgeCase))
    func duplicatesKept() {
        let refs = ["sandshell-claude", "sandshell-codex", "sandshell-claude"]
        #expect(KitStore.kits(refs, for: .claude) == ["sandshell-claude", "sandshell-claude"])
        #expect(KitStore.kits(refs, for: .codex) == ["sandshell-codex"])
    }
}

// MARK: - spec.yaml metadata

/// Each test gets its own kit folder under the temporary directory; `deinit` removes it.
final class KitStoreSpecTests {
    let kit: URL

    init() throws {
        kit = FileManager.default.temporaryDirectory
            .appendingPathComponent("SandshellKitStoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: kit, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: kit)
    }

    func writeSpec(_ lines: [String], lineEnding: String) throws {
        let text = lines.joined(separator: lineEnding) + lineEnding
        try Data(text.utf8).write(to: kit.appendingPathComponent("spec.yaml"))
    }

    @Test("displayName and description are read whatever the line endings", arguments: ["\n", "\r\n", "\r"])
    func readsTopLevelNameAndDescription(lineEnding: String) throws {
        try writeSpec(["schemaVersion: \"1\"", "kind: mixin", "displayName: GitHub SSH",
                       "description: 'Forwards the SSH agent'", "commands:", "  - echo hi"],
                      lineEnding: lineEnding)

        let spec = KitStore.parseSpec(at: kit.path)

        #expect(spec.displayName == "GitHub SSH")
        #expect(spec.summary == "Forwards the SSH agent", "Quotes are stripped, and no later line leaks in")
    }

    @Test("A folder without spec.yaml has no metadata", .tags(.kitStoreEdgeCase))
    func missingSpecHasNoMetadata() {
        let spec = KitStore.parseSpec(at: kit.path)
        #expect(spec.displayName == nil)
        #expect(spec.summary == nil)
    }
}

/// `KitStore.kitsToOffer`: what Sandshell asks about before it creates a
/// sandbox (the beads kit, unless the folder has it, has berg's kit — which
/// carries bd — or said not to ask).
struct KitOfferTests {
    @Test(arguments: [
        ([], [], true, ["beads"]),                                   // a folder with no kits: asked
        (["docker.io/docker/sandbox-kit-git:latest"], [], true, ["beads"]),
        (["beads"], [], true, []),                                   // already on
        (["berg"], [], true, []),                                    // berg's kit has bd
        (["/Users/someone/Code/sandshell-kits/berg"], [], true, []), // a clone of it
        (["git+https://github.com/xmas/sandshell-kits.git#dir=berg"], [], true, []),
        (["/Users/someone/Code/sandshell-kits/beads"], [], true, []),
        ([], ["beads"], true, []),                                   // Don't Ask for This Folder
        ([], [], false, []),                                         // a sandbox that takes no kits (Gemini)
    ] as [([String], [String], Bool, [String])])
    func beadsIsOfferedUnlessTheFolderHasBdOrDeclined(configured: [String], declined: [String],
                                                      takesKits: Bool, offered: [String]) {
        #expect(KitStore.kitsToOffer(configured: configured, declined: declined, takesKits: takesKits).map(\.ref) == offered)
    }

    /// sbx refuses two kits that provide bd, so a folder that has both (each
    /// turned on at some time) makes its sandboxes with berg's alone.
    @Test(arguments: [
        (["beads", "berg"], ["berg"]),
        (["/Users/someone/Code/sandshell-kits/berg", "docker.io/sbx/github-ssh:latest", "beads"],
         ["/Users/someone/Code/sandshell-kits/berg", "docker.io/sbx/github-ssh:latest"]),
        (["beads", "docker.io/sbx/github-ssh:latest"], ["beads", "docker.io/sbx/github-ssh:latest"]),
        (["docker.io/someone/berg:latest", "beads"], ["docker.io/someone/berg:latest", "beads"]),   // another berg
    ] as [([String], [String])])
    func beadsGivesWayToTheBergKit(configured: [String], kept: [String]) {
        #expect(KitStore.withoutRedundant(configured) == kept)
        #expect(KitStore.kits(configured, for: .claude) == kept)
    }

    @Test func theBeadsKitIsBundled() {
        #expect(KitStore.bundledKitNames.contains("beads"))
        #expect(KitStore.bundledKitName("beads") == "beads")
    }

    /// The beads and berg kits carry the same skill: where sbx finds it for any
    /// agent, and as the plugin Sandshell gives Claude.
    @Test func bothBeadsKitsShipTheSkill() throws {
        let kits = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appending(path: "kits")
        let plugin = try #require(SbxCommand.kitPlugins.first)
        let stages = try ["beads", "berg"].map { kit in
            let spec = try String(contentsOf: kits.appending(path: "\(kit)/spec.yaml"), encoding: .utf8)
            #expect(spec.contains("type: com.docker.sandbox/agent-skill@1"), "\(kit)")
            #expect(spec.contains("path: \(plugin)/skills/beads\n"), "\(kit)")
            let dockerfile = try String(contentsOf: kits.appending(path: "\(kit)/Dockerfile"), encoding: .utf8)
            let stage = try #require(dockerfile.components(separatedBy: " AS skill\n").dropFirst().first?
                .components(separatedBy: "\nFROM ").first, "\(kit) builds the skill")
            #expect(stage.contains("plugin=/out\(plugin) "), "\(kit)")
            return stage
        }
        #expect(stages[0] == stages[1], "the same skill in both")
    }

    @Test func aDeclinedOfferSurvivesSavingTheConfig() throws {
        var config = WorkspaceConfig(policy: MountPolicy())
        config.declinedKitOffers = ["beads"]
        let data = try JSONEncoder().encode(config)
        #expect(try JSONDecoder().decode(WorkspaceConfig.self, from: data).declinedKitOffers == ["beads"])
    }
}

struct XcodeOfferTests {
    @Test(arguments: [
        (["xcode"], nil, true),            // registered, not answered: asked
        (["github", "xcode"], nil, true),
        ([], nil, false),                  // not registered with sbx: nothing to offer
        (["github"], nil, false),
        (["xcode"], true, false),          // allowed already
        (["xcode"], false, false),         // Don't Ask for This Folder
    ] as [(Set<String>, Bool?, Bool)])
    func xcodeIsOfferedOnceItsRegisteredUntilAnswered(registered: Set<String>, answer: Bool?, asked: Bool) {
        #expect(WorkspaceController.shouldOfferXcode(registered: registered, answer: answer) == asked)
    }

    @Test(arguments: [nil, true, false] as [Bool?])
    func theAnswerSurvivesSavingTheConfig(answer: Bool?) throws {
        var config = WorkspaceConfig(policy: MountPolicy())
        #expect(config.usesXcode == nil, "a folder starts unanswered")
        config.usesXcode = answer
        let data = try JSONEncoder().encode(config)
        #expect(try JSONDecoder().decode(WorkspaceConfig.self, from: data).usesXcode == answer)
    }
}
