import Foundation
import Testing
@testable import Sandshell

struct BrowserCommandTests {
    @Test func aBrowserIsNamedForItsPageElseItsNumber() {
        #expect(BrowserRecord().name == "Browser" && BrowserRecord(number: 1).name == "Browser")
        #expect(BrowserRecord(number: 3).name == "Browser 3")
        #expect(BrowserRecord(url: URL(string: "http://localhost:3000/"), number: 3).name.hasPrefix("localhost:3000"))
        #expect(BrowserRecord(title: "Shop", number: 3).name == "Shop")
    }

    @Test(arguments: [
        (["open", "localhost:5173"], BrowserCommand.Action.open("localhost:5173", new: false)),
        (["open", "--new", "example.com"], .open("example.com", new: true)),
        (["read", "--all"], .read(all: true)),
        (["shot"], .shot(full: false)),
        (["click", "14"], .click(.ref(14), .single)),
        (["click", "Add", "to", "list", "--double"], .click(.name("Add to list"), .double)),
        (["click", "320,180", "--right"], .click(.point(320, 180), .right)),
        (["click", "css=#save"], .click(.css("#save"), .single)),
        (["type", "9", "2 cups flour", "--enter"], .type(.ref(9), "2 cups flour", add: false, enter: true)),
        (["type", "9", ""], .type(.ref(9), "", add: false, enter: false)),
        (["type", "9", "--", "--new"], .type(.ref(9), "--new", add: false, enter: false)),
        (["press", "cmd+k", "Enter"], .press(["cmd+k", "Enter"])),
        (["scroll", "down"], .scroll(.pages(0.85))),
        (["scroll", "up", "300"], .scroll(.by(dx: 0, dy: -300))),
        (["scroll", "Terms"], .scroll(.to(.name("Terms")))),
        (["wait", "Added", "--timeout", "600"], .wait("Added", seconds: 60)),
        (["upload", "3", "a.png", "b.png"], .upload(.ref(3), ["a.png", "b.png"])),
        (["dialog", "accept", "my", "name"], .dialog(accept: true, text: "my name")),
        (["size", "390x844"], .size(390, 844)),
        ([], .help),
    ])
    func reads(_ arguments: [String], as action: BrowserCommand.Action) throws {
        #expect(try BrowserCommand(arguments).action == action)
    }

    @Test func picksABrowserAnywhereInTheCommand() throws {
        #expect(try BrowserCommand(["click", "--in", "2", "Save"]) .browser == "2")
    }

    @Test(arguments: [["click"], ["type", "9"], ["press", "hyper+k"], ["press"], ["fly"], ["read", "--fast"], ["size", "10", "10"],
                      ["dialog", "maybe"], ["scroll", "down", "far"], ["wait", "x", "--timeout", "nan"], ["click", "--in"]])
    func refuses(_ arguments: [String]) {
        #expect(throws: BrowserCommand.Usage.self) { try BrowserCommand(arguments) }
    }

    @Test func keys() throws {
        #expect(try #require(BrowserKey("shift+Tab")).modifiers == [.shift])
        #expect(try #require(BrowserKey("A")).modifiers == [.shift])
        #expect(try #require(BrowserKey("cmd+v")).usesClipboard)
        #expect(try #require(BrowserKey("a")).types)
        #expect(try !#require(BrowserKey("Backspace")).types)
        #expect(BrowserKey("+")?.characters == "+")
    }
}

struct BrowserReachTests {
    private let sandbox = BrowserReach.sandbox(root: URL(filePath: "/tmp/folder"), ports: [5173: 5173, 3000: 49152])
    private func url(_ text: String) throws -> URL { try #require(URL(string: text)) }

    @Test(arguments: [("http://localhost:5173/a", "http://localhost:5173/a"), ("http://127.0.0.1:3000/a?b=1", "http://localhost:49152/a?b=1"),
                      ("http://localhost:49152/", "http://localhost:49152/"), ("https://example.com/x", "https://example.com/x")])
    func goesTo(_ asked: String, _ loaded: String) throws {
        #expect(try sandbox.resolve(url(asked)) == .success(url(loaded)))
    }

    @Test(arguments: ["http://localhost:8080/", "http://localhost/", "http://127.1:8080/", "http://2130706433/", "http://0x7f.1/", "http://[::1]:8080/",
                      "http://localhost.:8080/", "http://192.168.1.1/", "http://10.0.0.5:3000/", "http://172.20.1.1/", "http://100.100.1.1/", "http://169.254.169.254/",
                      "http://nas.local/", "http://router/", "http://mac.tail1234.ts.net/", "file:///etc/passwd", "file:///tmp/folder/../other", "sandshell://chat", "ftp://example.com/"])
    func aSandboxCantReach(_ address: String) throws {
        let to = try url(address)
        #expect(throws: BrowserReach.Refusal.self) { try sandbox.resolve(to).get() }
        #expect(!sandbox.allows(to))
        if to.scheme?.hasPrefix("http") == true { #expect(try BrowserReach.mac.resolve(to).get() == to, "a chat on this Mac can") }
    }

    /// A page's own link has to name the Mac's port: nothing rewrites it.
    @Test func aPageCantFollowTheSandboxsPort() throws {
        #expect(try !sandbox.allows(url("http://localhost:3000/")))
        #expect(try sandbox.allows(url("http://localhost:5173/next")))
    }

    @Test func addressesThatLeadBackHere() {
        #expect(BrowserAddress.isPrivate(ipv6: [UInt8](repeating: 0, count: 15) + [1]))
        #expect(BrowserAddress.isPrivate(ipv6: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 127, 0, 0, 1]))
        #expect(BrowserAddress.isPrivate(ipv6: [0xfd] + [UInt8](repeating: 0, count: 15)))
        #expect(!BrowserAddress.isPrivate(ipv6: [0x26, 0x06, 0x47] + [UInt8](repeating: 1, count: 13)))
        #expect(!BrowserAddress.isPrivate(host: "93.184.216.34"))
    }

    @Test(arguments: [("5173", "http://localhost:5173"), ("localhost:3000/a", "http://localhost:3000/a"), ("example.com", "https://example.com"),
                      ("https://a.b/c", "https://a.b/c"), ("how tall is it", "https://www.google.com/search?q=how%20tall%20is%20it")])
    func typed(_ text: String, _ address: String) { #expect(BrowserAddress.url(from: text)?.absoluteString == address) }

    @Test func aPathYouTypeIsThatFile() {
        #expect(BrowserAddress.url(from: "/Users/x/a b/page.html") == URL(filePath: "/Users/x/a b/page.html"))
        #expect(BrowserAddress.url(from: "~/page.html")?.path().hasSuffix("/page.html") == true)
        #expect(BrowserAddress.url(from: "~/page.html")?.isFileURL == true)
    }

    /// An agent's address is never a search, and a path in its folder is never
    /// asked of the website it's on.
    @Test(arguments: [
        ("/Users/x/app/_sheet.html", nil, "file:///Users/x/app/_sheet.html"),
        ("/Users/x/app/_sheet.html", "https://a.b/c", "file:///Users/x/app/_sheet.html"),
        ("/etc/hosts", nil, "file:///etc/hosts"),   // refused where it's loaded (BrowserReach)
        ("/about", "https://a.b/c", "https://a.b/about"),
        ("?q=1", "https://a.b/c", "https://a.b/c?q=1"),
        ("other.html", nil, "https://other.html"),
        ("./other.html", "file:///Users/x/app/page.html", "file:///Users/x/app/other.html"),
        ("5173", nil, "http://localhost:5173"),
        ("example.com", "https://a.b/c", "https://example.com"),
        ("how tall is it", nil, nil), ("secret-name", "https://a.b/c", nil), (".sandshell/x.html", nil, nil), ("#top", nil, nil), ("", nil, nil),
    ] as [(String, String?, String?)])
    func anAgentsAddressIsNeverASearch(said: String, page: String?, address: String?) {
        let url = BrowserAddress.url(fromAgent: said, on: page.flatMap(URL.init(string:)), root: URL(filePath: "/Users/x/app", directoryHint: .isDirectory))
        #expect(url?.absoluteString == address)
    }
}

@Suite(.tags(.fileSystem))
struct BrowserBridgeTests {
    private let root: URL
    private let bridge: BrowserBridge
    private var folder: URL { bridge.directory }

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "sandshell-browser-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        bridge = BrowserBridge(root: root)
    }

    private func leave(_ request: BrowserBridge.Request) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(request).write(to: folder.appending(path: "\(request.id).request"))
    }

    @Test func takesACommandOnceAndAnswersIt() throws {
        let request = BrowserBridge.Request(id: UUID(), session: UUID(), args: ["read"])
        try leave(request)
        #expect(bridge.take() == [request])
        #expect(bridge.take().isEmpty)
        let reply = BrowserBridge.Reply(ok: true, text: "Hi", file: nil)
        try bridge.answer(request.id, reply)
        let file = folder.appending(path: "\(request.id.uuidString.lowercased()).reply")
        #expect(try JSONDecoder().decode(BrowserBridge.Reply.self, from: Data(contentsOf: file)) == reply)
    }

    @Test func dropsACommandFromLongAgo() throws {
        try leave(.init(id: UUID(), session: nil, args: ["read"]))
        #expect(bridge.take(now: .now.addingTimeInterval(120)).isEmpty)
    }

    /// The folder is the agent's: a link there mustn't have the app write elsewhere.
    @Test func writesNothingThroughALink() throws {
        let outside = root.deletingLastPathComponent().appending(path: "outside-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: outside)
        #expect(throws: (any Error).self) { try bridge.answer(UUID(), .init(ok: true, text: "x")) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path(percentEncoded: false)).isEmpty)
    }

    @Test func replacesALinkRatherThanFollowIt() throws {
        let victim = root.appending(path: "victim")
        try Data("safe".utf8).write(to: victim)
        try bridge.write(Data("one".utf8), named: "a.png", in: "shots")
        let saved = folder.appending(path: "shots/a.png")
        try FileManager.default.removeItem(at: saved)
        try FileManager.default.createSymbolicLink(at: saved, withDestinationURL: victim)
        try bridge.write(Data("two".utf8), named: "a.png", in: "shots")
        #expect(try String(contentsOf: victim, encoding: .utf8) == "safe")
        #expect(try String(contentsOf: saved, encoding: .utf8) == "two")
    }

    @Test func uploadsOnlyTheFoldersFiles() throws {
        try Data("ours".utf8).write(to: root.appending(path: "ours.txt"))
        #expect(try String(contentsOf: bridge.copyForUpload("ours.txt"), encoding: .utf8) == "ours")
        let outside = FileManager.default.temporaryDirectory.appending(path: "secret-\(UUID().uuidString)")
        try Data("secret".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: root.appending(path: "link.txt"), withDestinationURL: outside)
        for path in ["link.txt", outside.path(percentEncoded: false), "../\(outside.lastPathComponent)", "missing"] {
            #expect(throws: BrowserBridge.Problem.self, "\(path)") { try bridge.copyForUpload(path) }
        }
    }

    @Test(arguments: [("../../x", "-..-x"), (".hidden", "hidden"), ("", "file"), ("a.png", "a.png")])
    func names(_ asked: String, _ saved: String) { #expect(BrowserBridge.fileName(asked) == saved) }

    @Test func aFoldersBrowsersAreKeptApart() throws {
        let storage = root.appending(path: "storage")
        var one = BrowserProfile.load(root: root, in: storage)
        one.agentsAllowed = true
        one.browsers = [BrowserRecord(session: UUID(), url: URL(string: "https://example.com"), title: "Example")]
        try one.save(in: storage)
        let again = BrowserProfile.load(root: root, in: storage)
        #expect(again.agentsAllowed && again.dataStore == one.dataStore && again.browsers.map(\.title) == ["Example"])
        let other = BrowserProfile.load(root: root.deletingLastPathComponent(), in: storage)
        #expect(!other.agentsAllowed && other.dataStore != one.dataStore && other.browsers.isEmpty)
    }
}
