import AppKit
import Combine
import Foundation
import SwiftUI
import Testing
@testable import Sandshell

struct NetworkRequestParsingTests {
    @Test("sbx's table of approvals reads by its header's columns")
    func table() throws {
        let text = """
        APPROVAL                                              SANDBOX      TITLE                 DETAIL                                                                              OPTIONS
        network:cWtN-4xUrNjxh4ouezcstgjrky6Rg57QfeRe3WEkyyY   my-sandbox   api.example.com:443   Protocol: TCP Resource type: domain approval required by policy "default network"   allow (Allow), dismiss (Dismiss)
        """
        let found = try #require(NetworkRequest.parse(text))
        let request = try #require(found.first)
        #expect(found.count == 1)
        #expect(request.id == "network:cWtN-4xUrNjxh4ouezcstgjrky6Rg57QfeRe3WEkyyY")
        #expect(request.sandbox == "my-sandbox")
        #expect(request.target == "api.example.com:443")
        #expect(request.detail.hasPrefix("Protocol: TCP"))
        #expect(request.options == [.init(id: "allow", label: "Allow"), .init(id: "dismiss", label: "Dismiss")])
    }

    @Test("JSON approvals, whatever the list's key and the fields' spelling", arguments: [
        #"[{"id":"network:abc","sandbox":"agate","title":"huggingface.co:443","detail":"Protocol: TCP","options":[{"id":"allow","label":"Allow"},{"id":"dismiss","label":"Dismiss"}]}]"#,
        #"{"approvals":[{"approval_id":"network:abc","sandbox_name":"agate","title":"huggingface.co:443","detail":"Protocol: TCP","options":["allow","dismiss"]}]}"#,
        #"{"items":[{"ID":"network:abc","sandbox":{"name":"agate"},"title":"huggingface.co:443","detail":"Protocol: TCP","options":"allow (Allow), dismiss (Dismiss)"}]}"#,
    ])
    func json(text: String) throws {
        let request = try #require(NetworkRequest.parse(text)?.first)
        #expect(request.id == "network:abc")
        #expect(request.sandbox == "agate")
        #expect(request.host == "huggingface.co")
        #expect(request.offers("allow") && request.offers("dismiss"))
    }

    @Test("What sbx 0.5x prints for `sbx policy approval ls --json`")
    func sbxJSON() throws {
        let text = """
        [
          {
            "created_at": "2026-12-21T10:54:19.742948-08:00",
            "detail": "Protocol: TCP\\nResource type: domain\\nno matching allow rule (default deny)",
            "id": "network:O938pEMguHemG8BG7lPVMGEp8q36FEKgU_HNlE44KYU",
            "options": [ { "id": "allow", "label": "Allow" }, { "id": "dismiss", "label": "Dismiss" } ],
            "sandbox_name": "agate",
            "title": "http-intake.logs.us5.datadoghq.com:443"
          }
        ]
        """
        let request = try #require(NetworkRequest.parse(text)?.first)
        #expect(request.id == "network:O938pEMguHemG8BG7lPVMGEp8q36FEKgU_HNlE44KYU")
        #expect(request.sandbox == "agate")
        #expect(request.host == "http-intake.logs.us5.datadoghq.com")
        #expect(request.summary == "Protocol: TCP · Resource type: domain · no matching allow rule (default deny)")
        #expect(request.options.map(\.label) == ["Allow", "Dismiss"])
        let created = try #require(request.createdAt)
        #expect(created == (try Date("2026-12-21T18:54:19Z", strategy: .iso8601)))
    }

    @Test("Nothing waiting is an empty list, not a failure", arguments: ["", "[]", "{}", #"{"approvals":[]}"#, #"{"approvals":null}"#])
    func empty(text: String) {
        #expect(NetworkRequest.parse(text) == [])
    }

    @Test("Text that isn't approvals is a failure", arguments: ["unknown command \"approval\" for \"sbx policy\"", "{not json"])
    func notApprovals(text: String) {
        #expect(NetworkRequest.parse(text) == nil)
    }

    @Test("The destination and the host, from sbx's title", arguments: [
        ("api.example.com:443", "api.example.com:443", "api.example.com"),
        ("GET api.example.com:443/v1/data", "api.example.com:443", "api.example.com"),
        ("localhost:5173", "localhost:5173", "localhost:5173"),
        ("example.org:80", "example.org:80", "example.org"),
    ])
    func destination(target: String, destination: String, host: String) {
        let request = NetworkRequest(id: "x", sandbox: "s", target: target, detail: "", options: [])
        #expect(request.destination == destination)
        #expect(request.host == host)
    }

    @Test("An approval that lists no options has sbx's two")
    func defaultOptions() {
        let request = NetworkRequest(id: "x", sandbox: "s", target: "a.com:443", detail: "", options: [])
        #expect(request.offers("allow") && request.offers("dismiss") && !request.offers("other"))
        let onlyAllow = NetworkRequest(id: "x", sandbox: "s", target: "a.com:443", detail: "", options: [.init(id: "allow", label: "Allow")])
        #expect(!onlyAllow.offers("dismiss"))
    }
}

@MainActor
struct NetworkRequestsTests {
    static func request(_ id: String, sandbox: String = "agate", host: String = "huggingface.co") -> NetworkRequest {
        NetworkRequest(id: id, sandbox: sandbox, target: "\(host):443", detail: "", options: [])
    }

    @Test("An everywhere answer settles every sandbox's request for the host; the others, just one")
    func settles() {
        let requests = NetworkRequests()
        requests.update([Self.request("a"), Self.request("b", sandbox: "code"), Self.request("c", host: "pypi.org")])
        let first = requests.pending[0]
        #expect(requests.settled(by: .allowEverywhere, for: first).map(\.id) == ["a", "b"])
        #expect(requests.settled(by: .blockEverywhere, for: first).map(\.id) == ["a", "b"])
        #expect(requests.settled(by: .allow, for: first).map(\.id) == ["a"])
        requests.update(requests.pending + [Self.request("d")])
        #expect(requests.settled(by: .block, for: first).map(\.id) == ["a", "d"], "its own sandbox's")
        #expect(requests.settled(by: .allowForNow, for: first).map(\.id) == ["a", "d"])
    }

    @Test("Pending follows sbx's list, remembering when each was first seen")
    func follows() {
        let requests = NetworkRequests()
        let start = Date(timeIntervalSince1970: 1_000)
        requests.update([Self.request("a")], now: start)
        requests.update([Self.request("a"), Self.request("b", sandbox: "code")], now: start.addingTimeInterval(60))
        #expect(requests.pending.map(\.id) == ["a", "b"])
        #expect(requests.firstSeen["a"] == start)
        #expect(requests.pending(in: "code").map(\.id) == ["b"])
        requests.update([Self.request("b", sandbox: "code")])
        #expect(requests.pending.map(\.id) == ["b"])
        #expect(requests.firstSeen["a"] == nil)
    }
}

struct NetworkAnswerTests {
    @Test("Each answer says where it holds")
    func titles() {
        #expect(NetworkAnswer.allCases.map { $0.title(sandbox: "agate") } == [
            "Block in “agate”", "Allow in “agate”", "Allow in “agate” for 1 Hour", "Block in All Sandboxes", "Allow in All Sandboxes"])
        #expect(NetworkAnswer.block.title() == "Block in This Sandbox")
    }

    @Test("Only answers that can be carried out are offered")
    func offered() {
        func answers(_ target: String, _ options: [String] = []) -> [NetworkAnswer] {
            NetworkRequest(id: "x", sandbox: "s", target: target, detail: "", options: options.map { .init(id: $0, label: $0) }).answers
        }
        #expect(answers("a.com:443") == NetworkAnswer.allCases)
        #expect(answers("a.com:443", ["dismiss"]) == [.block, .blockEverywhere, .allowEverywhere])
        // An hour's rule would open the whole host, not the one path asked for.
        #expect(!answers("GET a.com:443/v1").contains(.allowForNow))
    }

    @Test("An hour's allowance is kept until it's taken back")
    func allowances() throws {
        let suite = "network-allowances-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let allowances = NetworkAllowances(defaults: defaults)
        let start = Date(timeIntervalSince1970: 1_000)
        allowances.add(.init(sandbox: "agate", destination: "a.com:443", until: start))
        allowances.add(.init(sandbox: "agate", destination: "b.com:443", until: start + 60))
        allowances.add(.init(sandbox: "code", destination: "a.com:443", until: start + 60))
        // Read again, as the next launch would.
        let next = NetworkAllowances(defaults: defaults)
        #expect(next.expired(at: start - 1).isEmpty)
        #expect(next.expired(at: start).map(\.destination) == ["a.com:443"])
        #expect(next.destinations(in: "agate") == ["a.com:443", "b.com:443"])
        // Allowed again: one, with the later time.
        next.add(.init(sandbox: "agate", destination: "a.com:443", until: start + 90))
        #expect(next.all.count == 3 && next.expired(at: start).isEmpty)
        #expect(next.remove(sandbox: "agate", destination: "a.com:443"))
        #expect(!next.remove(sandbox: "agate", destination: "a.com:443"))
        #expect(next.all.map(\.sandbox) == ["agate", "code"])
    }
}

/// The window shows every line whole: it asks for the width of its longest one.
@MainActor
struct NetworkRequestsWindowTests {
    /// What the view asks for with these waiting, laid out in a window `width` wide.
    private func longestLine(_ pending: [NetworkRequest], width: CGFloat = 480) async throws -> CGFloat {
        let requests = NetworkRequests()
        requests.update(pending)
        var asked: CGFloat = 0
        let host = NSHostingView(rootView: NetworkRequestsView(requests: requests) { asked = $0 })
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 440), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        for _ in 0..<50 where asked == 0 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        return asked
    }

    private func request(host: String, sandbox: String = "agate-app-debug") -> NetworkRequest {
        NetworkRequest(id: host, sandbox: sandbox, target: "\(host):443",
                       detail: "Protocol: TCP\nResource type: domain\nno matching allow rule (default deny)", options: [])
    }

    @Test("A long host, sandbox or reason makes the window wider, not the text shorter")
    func asksForItsLongestLine() async throws {
        let usual = try await longestLine([request(host: "http-intake.logs.us5.datadoghq.com")])
        #expect(usual > 0)
        let host = String(repeating: "a-long-label.", count: 10) + "example.com"
        let text = (host as NSString).size(withAttributes: [.font: NSFont.role(.code)]).width
        #expect(try await longestLine([request(host: host)]) >= text)
        #expect(try await longestLine([request(host: "a.com", sandbox: host)]) > usual)
        // The same whatever width it's laid out in.
        #expect(try await longestLine([request(host: "http-intake.logs.us5.datadoghq.com")], width: 1200) == usual)
    }

    @Test("The window is as wide as its longest line, within its least size and the screen",
          arguments: [(300, 1400, 480), (612.4, 1400, 613), (2000, 1400, 1400), (600, 400, 480)] as [(CGFloat, CGFloat, CGFloat)])
    func width(lines: CGFloat, available: CGFloat, expected: CGFloat) {
        #expect(NetworkRequestsWindowController.contentWidth(lines: lines, available: available) == expected)
    }
}

@MainActor
struct ChatNetworkRequestTests {
    @Test func theCardAsksAboutItsSandboxsFirstRequestAndAnswers() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "chat-network-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.path(percentEncoded: false)
        let chat = ChatSessionView(session: ChatSession(title: "Claude", containerName: "agate", workdir: path, home: path))
        let waiting = CurrentValueSubject<[NetworkRequest], Never>([])
        chat.session.watchNetworkRequests(waiting.eraseToAnyPublisher())
        #expect(chat.askingForHost == nil)
        waiting.send([NetworkRequestsTests.request("a"), NetworkRequestsTests.request("b", host: "cdn-lfs.hf.co")])
        #expect(chat.askingForHost == "huggingface.co")
        var answers: [(String, NetworkAnswer)] = []
        chat.session.onNetworkAnswer = { answers.append(($0.id, $1)) }
        for id in ["block", "allow-for-now", "allow"] {
            try #require(ChatBrowserQuestionTests.button("chat-network-\(id)", in: chat)).performClick(nil)
        }
        #expect(answers.map(\.0) == ["a", "a", "a"])
        #expect(answers.map(\.1) == [.block, .allowForNow, .allow])
        let everywhere = try #require(ChatBrowserQuestionTests.button("chat-network-everywhere", in: chat) as? NSPopUpButton)
        #expect(everywhere.itemTitles.contains("Allow in All Sandboxes") && everywhere.itemTitles.contains("Block in All Sandboxes"))
        waiting.send([])
        #expect(chat.askingForHost == nil)
    }
}

struct StatusMenuNetworkTests {
    @Test("Waiting network requests count as needing you in the menu bar")
    func counts() {
        let idle = StatusMenuModel(entries: [], networkWaiting: 2)
        #expect(idle.symbol == "exclamationmark.shield.fill")
        #expect(idle.title == "2")
        #expect(idle.headline == "2 network requests")
        #expect(StatusMenuModel(entries: []).headline == "No agents working")
    }
}

// MARK: - Settings ▸ Network

/// The rules sbx lists, the calls it counts, and the grid made of both.
struct NetworkGridTests {
    static let approved = """
    { "rules": [
      { "id": "a550148b", "name": "approval:a550148b", "policy_id": "d32aba9f", "scope": "sandbox:gathr-space-v1",
        "applies_to": "sandbox:gathr-space-v1", "resource_type": "network", "decision": "allow", "resources": ["claude.ai:443"],
        "origin": "scoped", "layer": "local", "status": "active", "editable": true, "sandbox_id": "gathr-space-v1",
        "provenance": { "created_via": "approval" }, "actions": ["net:connect:tcp"] } ] }
    """

    @Test func aRuleAsSbxListsIt() {
        #expect(NetworkRule.parse(Self.approved) == [NetworkRule(resource: "claude.ai:443", sandbox: "gathr-space-v1")])
        #expect(NetworkRule.parse(#"{"rules":null}"#) == [] && NetworkRule.parse("no daemon") == nil)
    }

    @Test(arguments: [("kit", "local", "added", NetworkRule.Source.kit), ("scoped", "local", "provisioned", .kit), ("org", "org", "", .organization),
                      ("local", "local", "default", .builtIn), ("local", "local", "added", .yours)])
    func saysWhoseItIs(origin: String, layer: String, created: String, source: NetworkRule.Source) {
        let json = #"{"rules":[{"scope":"global","applies_to":"all","resource_type":"network","decision":"deny","resources":["a.com","b.com"],"#
            + #""origin":"\#(origin)","layer":"\#(layer)","status":"active","provenance":{"created_via":"\#(created)"},"actions":["net:connect:tcp","net:connect:udp"]},"#
            + #"{"scope":"global","resource_type":"network","decision":"allow","resources":["old.com"],"status":"inactive"}]}"#
        #expect(NetworkRule.parse(json) == ["a.com", "b.com"].map { NetworkRule(resource: $0, blocks: true, source: source) })
    }

    /// The blocks as sbx printed them on 2026-12-23, its catch-all last (no `created_via`).
    @Test func theBlocksAsSbxListsThem() throws {
        let json = """
        { "rules": [
          { "id": "e965e218", "name": "e965e218", "policy_id": "46ca88a1", "scope": "sandbox:code", "applies_to": "sandbox:code",
            "resource_type": "network", "decision": "deny", "resources": ["ads.example.com"], "origin": "scoped", "layer": "local",
            "status": "active", "editable": true, "sandbox_id": "code", "provenance": { "created_via": "added" }, "actions": ["net:connect:tcp"] },
          { "id": "b5cf6478", "name": "b5cf6478", "policy_id": "local-policy", "scope": "global", "applies_to": "all",
            "resource_type": "network", "decision": "deny", "resources": ["ads.example.com:443"], "origin": "local", "layer": "local",
            "status": "active", "editable": true, "provenance": { "created_via": "added" }, "actions": ["net:connect:tcp", "net:connect:udp"] },
          { "id": "default-deny-all", "name": "default-deny-all", "policy_name": "default-deny-all", "scope": "global", "applies_to": "all",
            "resource_type": "network", "decision": "deny", "resources": ["**"], "origin": "local", "layer": "local", "status": "active",
            "reason": "Implicit fallback when no applicable policy decides the request.", "editable": false,
            "actions": ["net:connect:tcp", "net:connect:udp"] } ] }
        """
        let rules = try #require(NetworkRule.parse(json))
        #expect(rules == [.init(resource: "ads.example.com", sandbox: "code", blocks: true), .init(resource: "ads.example.com:443", blocks: true)])
        let grid = NetworkGrid(sandboxes: ["agate", "code"], rules: rules, calls: [Self.called("other.com:443", "agate", 3, refused: true)])
        let ads = try #require(grid.rows.first { $0.id == "ads.example.com" }), other = try #require(grid.rows.first { $0.id == "other.com" })
        #expect(grid.state(of: ads, in: nil).isOwn && grid.state(of: ads, in: "agate").isBlockedForAll)
        #expect(grid.state(of: other, in: "agate").decision == .none && grid.state(of: other, in: nil).decision == .none)
    }

    /// The preset's catch-all only decides when no rule does; a person's own block of everything wins.
    @Test(arguments: [("default-deny-all", "default", false), ("default-deny-all", "", false), ("r1", "default", false), ("r1", "", false),
                      ("r1", "added", true), ("r1", "approval", true)])
    func thePresetsCatchAllIsNoBlock(name: String, created: String, blocks: Bool) throws {
        let json = #"{"rules":[{"name":"\#(name)","scope":"global","applies_to":"all","resource_type":"network","decision":"deny","resources":["**"],"#
            + #""origin":"local","layer":"local","status":"active","provenance":{"created_via":"\#(created)"},"actions":["net:connect:tcp"]},"#
            + #"{"scope":"global","applies_to":"all","resource_type":"network","decision":"allow","resources":["events.com"],"#
            + #""origin":"local","layer":"local","status":"active","provenance":{"created_via":"added"},"actions":["net:connect:tcp"]}]}"#
        let grid = NetworkGrid(sandboxes: ["agate"], rules: try #require(NetworkRule.parse(json)),
                               calls: [Self.called("events.com:443", "agate", 171, refused: true), Self.called("other.com:443", "agate", 3, refused: true)])
        let events = try #require(grid.rows.first { $0.id == "events.com" })
        for sandbox in ["agate", nil] {
            let state = grid.state(of: events, in: sandbox)
            #expect(state.decision == (blocks ? .blocked : .allowed))
            #expect(state.isBlockedForAll == (blocks && sandbox != nil))
        }
        #expect(grid.state(of: events, in: nil).isOwn == !blocks)
        let other = grid.rows.first { $0.id == "other.com" }
        #expect((other?.section == .called) == !blocks, "with no rule of its own, it's a host that was called")
        if let other { #expect(grid.state(of: other, in: "agate").decision == .none, "it asks") }
        #expect(!grid.isOpen)
    }

    /// As sbx printed it on 2026-10-19, with a blocked one and what isn't a call.
    @Test func theCallsAsSbxCountsThem() throws {
        let json = """
        { "updated_at": "2026-10-19T14:51:03.499694-07:00", "allowed": [
            { "sandbox_id": "box", "host": "ports.ubuntu.com:80", "proxy_type": "forward", "count": 20,
              "first_seen": "2026-10-17T14:06:58.450394-07:00", "last_seen": "2026-10-19T14:50:57.833808-07:00" },
            { "sandbox_id": "box", "host": "app.example.com", "proxy_type": "browser-open", "count": 1 } ],
          "blocked": [
            { "sandbox_id": "box", "host": "ads.example.com:443", "proxy_type": "transparent", "rule": "domain-blocked", "count": 3 },
            { "sandbox_id": "box", "host": "<further blocked attempts>", "count": 9 } ] }
        """
        let calls = try #require(NetworkCalls.parse(json))
        #expect(calls.map(\.host) == ["ports.ubuntu.com:80", "ads.example.com:443"])
        #expect(calls[0].calls.letThrough == 20 && calls[1].calls.refused == 3)
        #expect(try #require(calls[0].calls.first) < #require(calls[0].calls.last))
        #expect(NetworkCalls.parse(#"{"allowed":null,"blocked":[]}"#) == [])
    }

    @Test(arguments: [("**", "a.b.com:443", true), ("**.b.com", "a.b.com:443", true), ("**.b.com", "x.a.b.com:80", true), ("**.b.com", "b.com:443", false),
                      ("*.b.com", "a.b.com:443", true), ("*.b.com", "x.a.b.com:443", false), ("*.b.com", "**.b.com", false), ("**.b.com", "*.b.com", true),
                      ("b.com", "b.com:8080", true), ("b.com:443", "b.com:8080", false), ("b.com:443", "b.com", true), ("b.com", "ab.com:443", false)])
    func whatARuleCovers(pattern: String, host: String, covers: Bool) {
        #expect(NetworkRule.covers(pattern, host) == covers)
    }

    static func called(_ host: String, _ sandbox: String, _ count: Int, refused: Bool = false) -> NetworkCalls.Entry {
        .init(sandbox: sandbox, host: host, calls: NetworkCalls(letThrough: refused ? 0 : count, refused: refused ? count : 0))
    }

    static let grid = NetworkGrid(
        sandboxes: ["agate", "code"],
        rules: [.init(resource: "huggingface.co:443", sandbox: "agate"), .init(resource: "**.sentry.io", blocks: true),
                .init(resource: "x.sentry.io", sandbox: "code"), .init(resource: "gone.com", sandbox: "deleted"),
                .init(resource: "hub.berg.dev", sandbox: "code", source: .kit), .init(resource: "registry.npmjs.org:443", source: .builtIn)],
        calls: [called("huggingface.co:443", "agate", 6), called("huggingface.co:443", "code", 2, refused: true),
                called("o1.sentry.io:443", "code", 4, refused: true), called("o2.sentry.io:443", "agate", 5, refused: true),
                called("registry.npmjs.org:443", "code", 38), called("pypi.org:443", "code", 1, refused: true), called("a.com:443", "deleted", 99)])

    private func row(_ id: String) throws -> NetworkGrid.Row { try #require(Self.grid.rows.first { $0.id == id }) }

    @Test func hostsAreRowsWithTheirCalls() throws {
        let sections = Self.grid.sections(byCalls: true)
        #expect(sections.map(\.section) == [.yours, .called, .kits, .builtIn])
        #expect(sections[0].rows.map(\.id) == ["**.sentry.io", "huggingface.co", "x.sentry.io"], "the most called first")
        #expect(Self.grid.sections(byCalls: false)[0].rows.map(\.id) == ["**.sentry.io", "huggingface.co", "x.sentry.io"])
        #expect(!Self.grid.rows.contains { ["gone.com", "a.com"].contains($0.id) }, "a sandbox that's gone has no column")
        let sentry = try row("**.sentry.io")
        #expect(sentry.total.refused == 9 && sentry.hosts.map(\.id) == ["o2.sentry.io", "o1.sentry.io"], "a pattern has the hosts called under it")
        #expect(try row("huggingface.co").calls["code"]?.refused == 2 && row("huggingface.co").total.total == 8)
        #expect(Self.grid.sections(matching: "O1.sentry", byCalls: true).flatMap(\.rows).map(\.id) == ["**.sentry.io"])
    }

    @Test func aBlockWinsAndAHostFollowsTheRuleForAll() throws {
        let grid = Self.grid
        let own = grid.state(of: try row("huggingface.co"), in: "agate")
        #expect(own.decision == .allowed && own.isOwn)
        #expect(grid.state(of: try row("huggingface.co"), in: "code").decision == .none, "it asks")
        let beaten = grid.state(of: try row("x.sentry.io"), in: "code")
        #expect(beaten.decision == .blocked && !beaten.isOwn && beaten.isBlockedForAll, "its own allow doesn't count")
        let followed = grid.state(of: try row("registry.npmjs.org"), in: "agate")
        #expect(followed.decision == .allowed && !followed.isOwn)
        #expect(grid.state(of: try row("**.sentry.io"), in: nil).isOwn)
        #expect(!grid.isOpen && NetworkGrid(sandboxes: [], rules: [.init(resource: "**", source: .builtIn)], calls: []).isOpen)
    }

    @Test func aChangeTakesTheOppositeRuleAwayFirst() throws {
        let grid = Self.grid, face = try row("huggingface.co"), sentry = try row("**.sentry.io")
        let allowed = NetworkRule(resource: "huggingface.co:443", sandbox: "agate")
        #expect(grid.steps(for: face, in: "agate", to: .block) == [.remove(allowed), .block("huggingface.co:443", sandbox: "agate")])
        #expect(grid.steps(for: face, in: "agate", to: .allow) == [], "as it is")
        #expect(grid.steps(for: face, in: "agate", to: .noRule) == [.remove(allowed)])
        #expect(grid.steps(for: face, in: "code", to: .allowForHour) == [.allow("huggingface.co:443", sandbox: "code")])
        #expect(grid.steps(for: sentry, in: nil, to: .allow)
                == [.remove(.init(resource: "**.sentry.io", blocks: true)), .allow("**.sentry.io", sandbox: nil)])
        #expect(grid.steps(for: try row("hub.berg.dev"), in: "code", to: .noRule) == [], "a kit's isn't ours to take away")
    }

    @Test(arguments: [("https://Example.com/a?b", "example.com"), (" **.x.com ", "**.x.com"), ("localhost:5173", "localhost:5173"),
                      ("*", nil), ("", nil), ("a.com,b.com", nil), ("--force", nil), ("a b", nil)])
    func aTypedHost(typed: String, host: String?) { #expect(NetworkRule.host(typed: typed) == host) }
}

@MainActor
struct NetworkRulesModelTests {
    private struct Refused: LocalizedError { var errorDescription: String? { "sbx said no" } }

    /// An sbx of two sandboxes that keeps its rules here.
    @MainActor private final class FakeSbx {
        var rules = [NetworkRule(resource: "huggingface.co:443", sandbox: "agate")]
        var refuses = false
        let defaults: UserDefaults, suite = "network-rules-\(UUID().uuidString)"
        init() { defaults = UserDefaults(suiteName: suite)! }
        isolated deinit { defaults.removePersistentDomain(forName: suite) }

        func apply(_ step: NetworkRuleStep) throws {
            switch step {
            case .remove(let rule): rules.removeAll { $0 == rule }
            case .allow(let host, let sandbox): rules.append(.init(resource: host, sandbox: sandbox))
            case .block(let host, let sandbox):
                if refuses { throw Refused() }
                rules.append(.init(resource: host, sandbox: sandbox, blocks: true))
            }
        }
        var allowances: NetworkAllowances { NetworkAllowances(defaults: defaults) }
        var model: NetworkRulesModel {
            NetworkRulesModel(source: .init(rules: { self.rules }, calls: { [] }, sandboxes: { ["code", "agate"] },
                                            apply: { try self.apply($0) }, allowances: allowances))
        }
    }

    @Test func changesARuleAndShowsIt() async throws {
        let sbx = FakeSbx(), model = sbx.model
        await model.load()
        #expect(model.grid.sandboxes == ["agate", "code"])
        let row = try #require(model.grid.rows.first)
        #expect(await model.set(row, in: "agate", to: .block) == nil)
        #expect(sbx.rules == [.init(resource: "huggingface.co:443", sandbox: "agate", blocks: true)])
        #expect(model.grid.state(of: row, in: "agate").decision == .blocked && model.changing.isEmpty)
        #expect(await model.add("example.com", in: nil, to: .allow) == nil)
        #expect(sbx.rules.last == .init(resource: "example.com"))
    }

    @Test func aRefusedChangePutsTheOldRuleBack() async throws {
        let sbx = FakeSbx(), model = sbx.model
        sbx.refuses = true
        await model.load()
        let row = try #require(model.grid.rows.first)
        #expect(await model.set(row, in: "agate", to: .block) == "sbx said no")
        #expect(sbx.rules == [.init(resource: "huggingface.co:443", sandbox: "agate")])
    }

    @Test func anHourIsNotedUntilItsSetToSomethingElse() async throws {
        let sbx = FakeSbx(), model = sbx.model
        await model.load()
        let row = try #require(model.grid.rows.first)
        #expect(await model.set(row, in: "code", to: .allowForHour) == nil)
        #expect(sbx.allowances.destinations(in: "code") == ["huggingface.co:443"] && model.until(row, in: "code") != nil)
        #expect(await model.set(row, in: "code", to: .allow) == nil)
        #expect(sbx.allowances.all.isEmpty && sbx.rules.count == 2, "it lasts now")
        #expect(await model.set(row, in: "code", to: .noRule) == nil)
        #expect(sbx.rules.count == 1)
    }

    /// The sandboxes' names, like their cells, go under the hosts' column.
    @Test func theHostColumnCoversWhatScrollsUnderIt() async throws {
        let names = (10..<60).map { "sandbox-\($0)" }
        let model = NetworkRulesModel(source: .init(rules: { [.init(resource: "huggingface.co:443")] }, calls: { [] }, sandboxes: { names }, apply: { _ in }))
        await model.load()
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let view = NSHostingView(rootView: NetworkRulesPane(model: model))
        window.contentView = view
        window.setContentSize(view.fittingSize)
        func settle() async throws {
            try await Task.sleep(for: .milliseconds(300))
            window.layoutIfNeeded()
        }
        func scrollView(in view: NSView) -> NSScrollView? {
            (view as? NSScrollView) ?? view.subviews.lazy.compactMap(scrollView).first
        }
        try await settle()
        let scroll = try #require(scrollView(in: view))
        /// The header and the rows under it, as far as `width`.
        func picture(width: CGFloat) throws -> Data {
            var part = scroll.convert(scroll.bounds, to: view)
            part = NSRect(x: part.minX, y: view.isFlipped ? part.minY : part.maxY - 110, width: width, height: 110)
            let image = try #require(view.bitmapImageRepForCachingDisplay(in: part))
            view.cacheDisplay(in: part, to: image)
            return try #require(image.tiffRepresentation)
        }
        let before = try picture(width: 215), whole = try picture(width: 700)
        scroll.contentView.scroll(to: NSPoint(x: 190, y: scroll.contentView.bounds.minY))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle()
        #expect(try picture(width: 700) != whole, "it scrolled")
        #expect(try picture(width: 215) == before)
    }

    @Test func aCellSaysWhatItIsAndOffersWhatItCanBe() {
        func cell(_ state: NetworkGrid.State, _ sandbox: String? = "agate", calls: Int = 0, asking: Bool = false) -> NetworkRuleCell {
            NetworkRuleCell(host: "a.com", sandbox: sandbox, state: state, until: nil, calls: NetworkCalls(letThrough: calls),
                            isAsking: asking, isChanging: false) { _ in }
        }
        let own = cell(.init(decision: .allowed, own: .init(resource: "a.com", sandbox: "agate"), isOwn: true), calls: 1204)
        #expect(own.look.word == "Allow" && own.details.contains("1,204 let through"))
        #expect(own.menu().items.filter { $0.state == .on }.map(\.title) == ["Allow"])
        #expect(cell(.init()).look.word == "asks" && cell(.init(), nil).look.word == "–" && cell(.init(), asking: true).look.word == "Asking")
        #expect(!cell(.init(), nil).menu().items.contains { $0.title == "Allow for 1 Hour" }, "an hour is one sandbox's")
        let beaten = cell(.init(decision: .blocked, isBlockedForAll: true))
        #expect(beaten.look.word == "blocked" && beaten.menu().items.filter(\.isEnabled).map(\.title).contains("Block"))
        #expect(beaten.menu().items.first { $0.title == "Allow" }?.isEnabled == false)
    }
}
