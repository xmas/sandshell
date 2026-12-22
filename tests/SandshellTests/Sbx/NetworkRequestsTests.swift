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
