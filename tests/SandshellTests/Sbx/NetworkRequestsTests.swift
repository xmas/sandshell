import AppKit
import Combine
import Foundation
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
        #expect(requests.settled(by: .dismiss, for: first).map(\.id) == ["a"])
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

@MainActor
struct ChatNetworkRequestTests {
    @Test func theCardAsksAboutItsSandboxsFirstRequestAndAnswers() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "chat-network-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.path(percentEncoded: false)
        let chat = ChatSessionView(session: ChatSession(title: "Claude", containerName: "agate", workdir: path, home: path))
        let waiting = CurrentValueSubject<[NetworkRequest], Never>([])
        chat.watchNetworkRequests(waiting.eraseToAnyPublisher())
        #expect(chat.askingForHost == nil)
        waiting.send([NetworkRequestsTests.request("a"), NetworkRequestsTests.request("b", host: "cdn-lfs.hf.co")])
        #expect(chat.askingForHost == "huggingface.co")
        var answers: [(String, NetworkAnswer)] = []
        chat.onNetworkAnswer = { answers.append(($0.id, $1)) }
        try #require(ChatBrowserQuestionTests.button("chat-network-allow-everywhere", in: chat)).performClick(nil)
        try #require(ChatBrowserQuestionTests.button("chat-network-allow", in: chat)).performClick(nil)
        #expect(answers.map(\.0) == ["a", "a"])
        #expect(answers.map(\.1) == [.allowEverywhere, .allow])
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
