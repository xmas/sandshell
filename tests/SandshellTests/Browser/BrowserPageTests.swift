import AppKit
import Testing
import WebKit
@testable import Sandshell

/// A browser driven off screen, with the events an agent's commands send.
@MainActor
@Suite(.serialized)
struct BrowserPageTests {
    private func page(_ html: String) async throws -> BrowserPage {
        let page = BrowserPage(reach: .mac, dataStore: .nonPersistent())
        page.goOffscreen()
        page.web.loadHTMLString(html, baseURL: URL(string: "http://localhost:5173/"))
        await page.settle()
        return page
    }

    @Test func readsAPageWithNumbers() async throws {
        let page = try await page("""
        <title>Pancakes</title><h1>Pancakes</h1><p>Takes <b>20 minutes</b>.</p><a href="/all">All recipes</a>
        <label for="q">Servings</label><input id="q" value="8"><input type="password" value="hunter2" placeholder="Password">
        <select aria-label="Units"><option>Cups</option><option selected>Grams</option></select>
        <button>Add</button><div style="display:none"><button>Hidden</button></div>
        """)
        defer { page.close() }
        let outline = try await page.read()
        #expect(outline.title == "Pancakes" && outline.count == 5)
        #expect(outline.lines.contains("# Pancakes") && outline.lines.contains("Takes 20 minutes."))
        #expect(outline.lines.contains(#"[1] link "All recipes" -> /all"#))
        #expect(outline.lines.contains(#"[2] field "Servings" = "8""#))
        #expect(outline.lines.contains(#"[4] menu "Units" = "Grams" (also: Cups)"#))
        #expect(!outline.lines.joined().contains("hunter2") && !outline.lines.joined().contains("Hidden"))
    }

    @Test func clicksTypesAndPressesAsAPersonWould() async throws {
        let page = try await page("""
        <input id=i aria-label=Item value=old><select aria-label=Size><option>S</option><option>L</option></select>
        <button onclick="document.title=event.isTrusted+' '+document.getElementById('i').value">Add</button>
        <script>onkeydown = e => { window.key = e.key + ' ' + e.isTrusted }</script>
        """)
        defer { page.close() }
        #expect(try await page.type(.name("Item"), "2 eggs", add: false, enter: false, by: "Claude") == #"Typed "2 eggs" in field "Item"."#)
        #expect(try await page.type(.name("Item"), " please", add: true, enter: true, by: "Claude").contains("Pressed Enter"))
        #expect(try await page.type(.name("Size"), "l", add: false, enter: false, by: "Claude") == #"Chose "L" in menu "Size"."#)
        #expect(try await page.click(.name("add"), .single, by: "Claude") == #"Clicked button "Add"."#)
        await page.settle()
        #expect(page.title == "true 2 eggs please")
        #expect(try await page.eval("window.key") == "Enter true")
        await #expect(throws: BrowserPage.Problem.self, "a menu would open on the user's screen") { try await page.click(.name("Size"), .single, by: "Claude") }
    }

    // MARK: How big it's drawn

    /// In a pane: a window that isn't the one off screen.
    private func shown(_ html: String, width: CGFloat) async throws -> (page: BrowserPage, window: NSWindow) {
        let page = try await page(html)
        let window = NSWindow(contentRect: NSRect(x: -6000, y: 0, width: width, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        page.web.frame = NSRect(x: 0, y: 0, width: width, height: 600)
        page.web.autoresizingMask = []
        window.contentView?.addSubview(page.web)
        return (page, window)
    }
    private func until(_ test: () async throws -> Bool) async rethrows -> Bool {
        for _ in 0..<60 {
            if try await test() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return try await test()
    }
    private static let mockup = "<body style='margin:0;width:1280px;height:800px;overflow:hidden'><button style='position:absolute;left:1180px;top:20px'>Far</button></body>"

    @Test func aFixedPageFitsItsPaneAndFollowsIt() async throws {
        let (page, window) = try await shown(Self.mockup, width: 640)
        defer { page.close(); window.close() }
        #expect(await until { abs(page.web.pageZoom - 0.5) < 0.001 }, "zoomed to \(page.web.pageZoom)")
        page.web.setFrameSize(NSSize(width: 960, height: 600))
        #expect(abs(page.web.pageZoom - 0.75) < 0.001, "the pane got wider")
        page.web.setFrameSize(NSSize(width: 1500, height: 600))
        #expect(page.web.pageZoom == 1, "never larger than it is")
        page.web.setFrameSize(NSSize(width: 640, height: 600))
        #expect(try await page.click(.name("Far"), .single, by: "Claude") == #"Clicked button "Far"."#, "an agent's clicks land on it, small as it is")
    }

    @Test(arguments: ["", "<!doctype html>"])
    func atItsActualSizeAFixedPageScrollsSideways(_ doctype: String) async throws {
        let (page, window) = try await shown(doctype + Self.mockup, width: 640)
        defer { page.close(); window.close() }
        #expect(await until { page.web.pageZoom < 1 })
        page.zoom(.actual)
        #expect(page.web.pageZoom == 1)
        #expect(try await page.eval("getComputedStyle(document.documentElement).overflowX") == "auto", "it shut its own scrolling off")
        _ = try await page.scroll(.by(dx: 400, dy: 0))
        #expect(try await page.eval("scrollX") == "400")
        // And as a trackpad or a wheel does.
        let wheel = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: 0, wheel2: 150, wheel3: 0))
        page.web.scrollWheel(with: try #require(NSEvent(cgEvent: wheel)))
        #expect(try await until { try await page.eval("scrollX") == "250" }, "the wheel moves it back")
        page.zoom(.fit)
        #expect(await until { abs(page.web.pageZoom - 0.5) < 0.001 })
        page.zoom(.bigger)
        #expect(page.web.pageZoom == 0.67)
    }

    /// An ordinary site keeps its size: it follows the pane, scrolls, or hides
    /// something hung over its edge on purpose.
    @Test(arguments: [
        "<body style='margin:0'><p>Text</p></body>",
        "<body style='margin:0'><div style='width:1400px;height:40px'>Wide table</div></body>",
        "<body style='margin:0;overflow-x:hidden'><div style='width:1400px;height:40px'>Carousel</div></body>",
    ])
    func anOrdinaryPageIsntShrunk(_ html: String) async throws {
        let (page, window) = try await shown(html, width: 640)
        defer { page.close(); window.close() }
        try await Task.sleep(for: .milliseconds(500))
        #expect(page.web.pageZoom == 1)
        #expect(try await page.eval("document.documentElement.style.overflow || 'untouched'") == "untouched")
    }

    @Test func offScreenAPageIsItsActualSize() async throws {
        let page = try await page(Self.mockup)
        defer { page.close() }
        _ = try page.resize(390, 844)
        try await Task.sleep(for: .milliseconds(400))
        #expect(page.web.pageZoom == 1, "an agent asked to see it at that size")
    }

    /// Its window can't be seen or clicked even where macOS moves it onto the
    /// screen, and the page in it still runs and is drawn for its agent.
    @Test func offScreenItCantBeSeenButGoesOn() async throws {
        let page = try await page("<body style='margin:0;background:#c00'><script>window.ran = 'yes'</script></body>")
        defer { page.close() }
        #expect(page.isOffscreen && page.offscreenWindow.alphaValue == 0 && page.offscreenWindow.ignoresMouseEvents)
        #expect(try await page.eval("window.ran") == "yes")
        let picture = try #require(NSBitmapImageRep(data: try await page.picture(full: false).data))
        let color = try #require(picture.colorAt(x: 300, y: 300)?.usingColorSpace(.sRGB))
        #expect(color.redComponent > 0.6 && color.greenComponent < 0.2, "drawn: \(color)")
    }

    @Test func leavesSecretsToTheUser() async throws {
        let page = try await page("<input type=password aria-label=Password autofocus><script>document.querySelector('input').focus()</script>")
        defer { page.close() }
        await #expect(throws: BrowserPage.Problem.self) { try await page.type(.name("Password"), "x", add: false, enter: false, by: "Claude") }
        _ = try await page.click(.name("Password"), .single, by: "Claude")
        await #expect(throws: BrowserPage.Problem.self) { try await page.press(keys: ["x"]) }
        await #expect(throws: BrowserPage.Problem.self, "the user's clipboard") { try await page.press(keys: ["cmd+v"]) }
    }

    /// `srcdoc` frames with `sandbox` have an origin of their own, as another site's do.
    @Test func reachesIntoAFrame() async throws {
        let page = try await page("""
        <button>Outside</button><div style="height:1500px"></div>
        <iframe sandbox="allow-scripts" style="width:300px;height:120px;border:3px solid" srcdoc="<button onclick='this.textContent=&quot;Done &quot;+event.isTrusted'>Inside</button>"></iframe>
        """)
        defer { page.close() }
        let outline = try await page.read()
        #expect(outline.lines.contains(#"[2] button "Inside""#), "\(outline.lines)")
        _ = try await page.click(.ref(2), .single, by: "Claude")
        await page.settle()
        #expect(try await page.hasText("Done true"))
    }

    @Test func saysWhenAClickWouldntLand() async throws {
        let page = try await page(#"<button>Under</button><div role=button aria-label=Cover style="position:fixed;inset:0;background:#fff8"></div><button>Twin</button><button>Twin</button>"#)
        defer { page.close() }
        await #expect { try await page.click(.name("Under"), .single, by: "Claude") } throws: { $0.localizedDescription.contains("covered by") }
        await #expect { try await page.click(.name("Twin"), .single, by: "Claude") } throws: { $0.localizedDescription.hasPrefix("2 things") }
        await #expect { try await page.click(.ref(40), .single, by: "Claude") } throws: { $0.localizedDescription.contains("read` again") }
    }

    @Test func aDialogIsHandedToTheAgent() async throws {
        let page = try await page("<button onclick=\"document.title=prompt('Your name?','x')\">Ask</button>")
        defer { page.close() }
        _ = try await page.click(.name("Ask"), .single, by: "Claude")
        await page.settle()
        #expect(page.dialog?.message == "Your name?")
        await #expect(throws: BrowserPage.Problem.self) { try await page.read() }
        #expect(page.answerDialog("Ada"))
        await page.settle()
        #expect(page.title == "Ada")
    }

    @Test func dragsWithThePointerAndByDataTransfer() async throws {
        let page = try await page("""
        <style>div{position:absolute;width:80px;height:80px;background:#ccc}</style>
        <div id=a role=button aria-label=Knob></div><div id=b style="left:300px" role=button aria-label=End></div>
        <div id=c style="top:200px" role=button aria-label=Card draggable=true></div><div id=d style="top:200px;left:300px" role=button aria-label=Bin></div>
        <script>const g=i=>document.getElementById(i);
        g('a').onmousedown=()=>{onmousemove=e=>window.x=e.clientX;onmouseup=e=>{window.up=e.isTrusted;onmousemove=null}};
        g('c').ondragstart=e=>e.dataTransfer.setData('text/plain','card');g('d').ondragover=e=>e.preventDefault();g('d').ondrop=e=>window.got=e.dataTransfer.getData('text/plain');</script>
        """)
        defer { page.close() }
        _ = try await page.drag(.name("Knob"), .name("End"), by: "Claude")
        #expect(try await page.eval("[Math.round(x), up]") == "[\n 340,\n true\n]")
        _ = try await page.drag(.name("Card"), .name("Bin"), by: "Claude")
        #expect(try await page.eval("got") == "card")
    }

    @Test func keepsItsConsoleAndRequests() async throws {
        let page = try await page("<script>console.error('bad', {a: 1}); console.log('fine'); fetch('data:,x')</script>")
        defer { page.close() }
        #expect(page.unseenErrors == 1)
        let lines = page.log(network: false, all: false)
        #expect(lines.contains(.init(level: "error", text: #"bad {"a":1}"#)) && lines.contains(.init(level: "log", text: "fine")))
        #expect(page.log(network: false, all: false).isEmpty)
        #expect(page.log(network: true, all: false).contains { $0.text.hasPrefix("GET data:,x -> 200") })
    }

    @Test func takesPictures() async throws {
        let page = try await page("<body style='margin:0;background:#06c'><div style='height:3000px'></div></body>")
        defer { page.close() }
        let shown = try await page.picture(full: false), whole = try await page.picture(full: true)
        #expect(shown.size == BrowserPage.offscreenSize)
        #expect(whole.size.height > 2900)
        let image = try #require(NSBitmapImageRep(data: shown.data))
        let color = try #require(image.colorAt(x: 20, y: 20)?.usingColorSpace(.sRGB))
        #expect(color.blueComponent > 0.6 && color.redComponent < 0.3)
    }

    @Test func runsScripts() async throws {
        let page = try await page("<p>Hi</p>")
        defer { page.close() }
        #expect(try await page.eval("document.querySelector('p').textContent") == "Hi")
        #expect(try await page.eval("const n = 2; return n + 1") == "3")
        await #expect { try await page.eval("nope()") } throws: { $0.localizedDescription.contains("nope") }
    }

    /// WebKit compiles the rules, and addresses off limits aren't loaded.
    @Test func aPageCantReachThisMacsServers() async throws {
        let root = FileManager.default.temporaryDirectory
        let page = BrowserPage(reach: .mac, dataStore: .nonPersistent())
        defer { page.close() }
        try await page.setReach(.sandbox(root: root, ports: [5173: 5173]))
        #expect(page.rules != nil, "WebKit took the rules")
        #expect(throws: BrowserPage.Problem.self) { try page.load(#require(URL(string: "http://localhost:8080/"))) }
        #expect(throws: BrowserPage.Problem.self) { try page.load(URL(filePath: "/etc/hosts")) }
    }

    @Test func aHubAsksOnceThenKeepsTheAnswer() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "sandshell-hub-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("<title>Local</title><button>Go</button>".utf8).write(to: root.appending(path: "a.html"))
        let storage = root.appending(path: "storage"), session = UUID(), hub = BrowserHub(root: root, storage: storage)
        defer { hub.stop() }
        let address = root.appending(path: "a.html").absoluteString
        #expect(await hub.reply(to: ["read"], from: session).ok == false, "nothing open")

        func open(_ allowed: Bool) async -> BrowserBridge.Reply {
            async let reply = hub.reply(to: ["open", address], from: session)
            while hub.question == nil { try? await Task.sleep(for: .milliseconds(10)) }
            hub.answer(allowed)
            return await reply
        }
        #expect(await open(false).ok == false)
        #expect(hub.browsers(of: session).isEmpty, "nothing's left of one that wasn't allowed")
        let opened = await open(true)
        #expect(opened.ok && opened.text.contains("Local"), "\(opened.text)")
        #expect(BrowserProfile.load(root: root, in: storage).agentsAllowed)

        let id = try #require(hub.browsers(of: session).first?.id)
        #expect(await hub.reply(to: ["click", "Go"], from: session).ok)
        #expect(await hub.reply(to: ["read"], from: UUID()).ok == false, "another chat's browser isn't this one's")
        hub.takeOver(id)
        let refused = await hub.reply(to: ["click", "Go"], from: session)
        #expect(!refused.ok && refused.text.contains("took this browser over"))
        #expect(await hub.reply(to: ["read"], from: session).ok, "looking still works")
        hub.giveBack(id)
        let shot = await hub.reply(to: ["shot"], from: session)
        let file = try #require(shot.file)
        #expect(FileManager.default.fileExists(atPath: root.appending(path: ".sandshell/browser/\(file)").path(percentEncoded: false)))
        #expect(await hub.reply(to: ["close"], from: session).ok)
        #expect(hub.browsers(of: session).isEmpty)
    }
}

/// What an agent's commands do, from its words to the page and back.
@MainActor
@Suite(.serialized)
final class BrowserHubTests {
    private let root: URL
    private let hub: BrowserHub
    private let chat = UUID()

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "browser-hub-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        hub = BrowserHub(root: root, storage: root.appending(path: "storage"), bridge: BrowserBridge(root: root, directory: root.appending(path: "bridge")))
        try Data("""
        <title>Shop</title><h1>Pancakes</h1><a href="b.html">Next</a>
        <button onclick="document.title=prompt('Your name?','x')">Ask</button>
        <button oncontextmenu="document.title='menu '+event.isTrusted">Right</button>
        <button onclick="window.open('b.html')">Popup</button>
        <input type=file aria-label=Photo onchange="document.title='got '+this.files[0].name">
        """.utf8).write(to: root.appending(path: "a.html"))
        try Data("<title>Second</title><p>Page two</p>".utf8).write(to: root.appending(path: "b.html"))
        try Data("x".utf8).write(to: root.appending(path: "photo.png"))
    }

    isolated deinit {
        hub.stop()
        try? FileManager.default.removeItem(at: root)
    }

    private func run(_ args: String...) async -> BrowserBridge.Reply { await hub.reply(to: args, from: chat) }
    private var page: String { root.appending(path: "a.html").absoluteString }
    private func title() async -> String { await run("eval", "document.title").text }

    /// Opens the page with the permission given.
    private func open() async throws {
        hub.setAgentsAllowed(true)
        let reply = await run("open", page)
        try #require(reply.ok, "\(reply.text)")
    }

    /// Blank ones are numbered, and keep their number while others come and go.
    @Test func browsersHaveNamesOfTheirOwn() async throws {
        hub.setAgentsAllowed(true)
        for _ in 0..<2 { #expect(await run("open", "data:text/html,<p>a</p>", "--new").ok) }
        let listed = await run("list").text
        let names = listed.split(separator: "\n").map { $0.split(separator: "  ")[0].split(separator: " ", maxSplits: 1)[1] }
        #expect(names.count == 2 && Set(names).count == 2, "\(listed)")
    }

    @Test(arguments: [false, true])
    func asksOnceAndKeepsAYes(_ allowed: Bool) async throws {
        let opening = Task { await run("open", page) }
        for _ in 0..<500 where hub.question == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(hub.question?.browser == hub.browsers(of: chat).first?.id)
        hub.answer(allowed)
        let reply = await opening.value
        #expect(reply.ok == allowed, "\(reply.text)")
        #expect(hub.browsers(of: chat).count == (allowed ? 1 : 0), "a no leaves nothing behind")
        #expect(BrowserProfile.load(root: root, in: root.appending(path: "storage")).agentsAllowed == allowed)
    }

    /// WebKit's own menu would open on the user's screen, and hold the app.
    @Test func aRightClickReachesThePageAndOpensNoMenu() async throws {
        try await open()
        let opened = NotificationCounter(NSMenu.didBeginTrackingNotification)
        #expect(await run("click", "Right", "--right").ok)
        #expect(await title().hasPrefix("menu true"))
        #expect(opened.count == 0)
    }

    @Test func handsOverADialogAndWaitsForItsAnswer() async throws {
        try await open()
        #expect(await run("click", "Ask").text.contains("Your name?"))
        #expect(await !run("read").ok)
        #expect(await run("dialog", "accept", "Ada").ok)
        #expect(await title().hasPrefix("Ada"))
    }

    @Test func uploadsOnlyFromTheFolder() async throws {
        try await open()
        #expect(await run("upload", "Photo", "photo.png").ok)
        #expect(await title().hasPrefix("got photo.png"))
        #expect(await !run("upload", "Photo", "/etc/hosts").ok)
    }

    @Test func keepsToTheFolderAndOffThisMacsPorts() async throws {
        try await open()
        for address in ["file:///etc/hosts", "localhost:9"] { #expect(await !run("open", address).ok, "\(address)") }
        #expect(hub.browsers(of: chat).count == 1)
    }

    @Test func stopsWhenTakenOverButStillLooks() async throws {
        try await open()
        let id = try #require(hub.browsers(of: chat).first?.id)
        hub.takeOver(id)
        #expect(await run("click", "Next").text.contains("took this browser over"))
        #expect(await run("read").ok)
        hub.giveBack(id)
        #expect(await run("click", "Next").ok)
        #expect(await title().hasPrefix("Second"))
    }

    @Test func savesPicturesWhereTheAgentCanReadThem() async throws {
        try await open()
        let file = try #require(await run("shot").file)
        let image = try #require(NSBitmapImageRep(data: Data(contentsOf: root.appending(path: "bridge/\(file)"))))
        #expect(image.pixelsWide > 700)
    }

    @Test func aPageThatClosesItselfGivesWayToTheOneItCameFrom() async throws {
        try await open()
        let first = try #require(hub.browsers(of: chat).first?.id)
        var shown: [UUID] = []
        hub.show = { shown.append($0.id) }
        _ = await run("click", "Popup")
        let popup = try #require(hub.browsers(of: chat).last?.id)
        #expect(popup != first && shown == [popup])
        _ = await hub.reply(to: ["eval", "window.close()", "--in", "2"], from: chat)
        for _ in 0..<200 where hub.record(popup) != nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(hub.browsers(of: chat).map(\.id) == [first] && shown == [popup, first])
    }

    @Test func aChatsBrowsersAreItsOwn() async throws {
        try await open()
        #expect(await hub.reply(to: ["read"], from: UUID()).text.contains("no browser open"))
        #expect(await run("close").ok)
        #expect(hub.browsers(of: chat).isEmpty)
    }
}

/// How often a notification came.
@MainActor
private final class NotificationCounter {
    private(set) var count = 0
    private var token: (any NSObjectProtocol)?
    init(_ name: Notification.Name) {
        token = NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.count += 1 }
        }
    }
    isolated deinit { if let token { NotificationCenter.default.removeObserver(token) } }
}
