import AppKit
import Testing
@testable import Sandshell

/// `NSColor.hex` and `hexString` (Theme/Theme.swift): every color token and
/// saved preference goes through them.
struct ColorHexTests {
    @Test(arguments: ["d97757", "1d63ed", "000000", "ffffff", "0c0d11"])
    func hexRoundTrips(hex: String) {
        #expect(NSColor.hex(hex).hexString == hex)
    }

    @Test func aLeadingHashIsIgnored() {
        #expect(NSColor.hex("#4f8bff").hexString == "4f8bff")
    }

    @Test func uppercaseDigitsRead() {
        #expect(NSColor.hex("D97757").hexString == "d97757")
    }

    @Test(.tags(.edgeCase), arguments: ["", "#", "zz", "not a color"])
    func textThatIsntHexIsBlack(text: String) {
        #expect(NSColor.hex(text).hexString == "000000")
    }

    @Test func colorIsOpaqueSRGB() {
        let color = NSColor.hex("16a34a")
        #expect(color.colorSpace == .sRGB)
        #expect(color.alphaComponent == 1)
    }
}

/// Reading the user's Ghostty theme, from a Ghostty laid out in a temp folder.
struct GhosttyThemeTests {
    private func withHome(_ body: (URL) throws -> Void) throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "ghostty-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try body(home)
    }

    private func write(_ text: String, _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func config(_ home: URL) -> URL { home.appending(path: ".config/ghostty/config") }
    private func theme(_ home: URL, _ name: String) -> URL { home.appending(path: ".config/ghostty/themes/\(name)") }

    @Test func notInstalledIsNothing() throws {
        try withHome { home in
            #expect(GhosttyTheme.load(home: home, xdg: nil, apps: [home.appending(path: "Ghostty.app")]) == nil)
        }
    }

    @Test func lightAndDarkThemesAreEachUsed() throws {
        try withHome { home in
            try write("theme = dark:Night,light:Day\n", config(home))
            try write("background = #111111\nforeground = eeeeee\npalette = 1=#ff0000\n", theme(home, "Night"))
            try write("background = #fafafa\nforeground = #222222\npalette = 1 = #aa0000\n", theme(home, "Day"))
            let got = try #require(GhosttyTheme.load(home: home, xdg: nil, apps: []))
            #expect(got.dark.background == "111111" && got.dark.ansi[1] == "ff0000")
            #expect(got.light.background == "fafafa" && got.light.ansi[1] == "aa0000")
            #expect(got.dark.cursor == "eeeeee", "A theme with no cursor color uses its foreground")
        }
    }

    @Test func oneThemeServesBoth() throws {
        try withHome { home in
            try write("# my config\ntheme = \"Only\"\n", config(home))
            try write("background = #123456\n", theme(home, "Only"))
            let got = try #require(GhosttyTheme.load(home: home, xdg: nil, apps: []))
            #expect(got.light.background == "123456" && got.dark.background == "123456")
        }
    }

    @Test func theConfigsOwnColorsWinOverTheTheme() throws {
        try withHome { home in
            try write("theme = Only\nbackground = #000000\npalette = 3=#abc\n", config(home))
            try write("background = #123456\nforeground = #654321\n", theme(home, "Only"))
            let got = try #require(GhosttyTheme.load(home: home, xdg: nil, apps: []))
            #expect(got.dark.background == "000000" && got.dark.foreground == "654321" && got.dark.ansi[3] == "aabbcc")
        }
    }

    @Test func themesComeFromTheAppToo() throws {
        try withHome { home in
            let app = home.appending(path: "Ghostty.app")
            try write("background = #0a0b0c\n", app.appending(path: "Contents/Resources/ghostty/themes/Bundled"))
            try write("theme = Bundled\n", config(home))
            #expect(GhosttyTheme.load(home: home, xdg: nil, apps: [app])?.dark.background == "0a0b0c")
        }
    }

    @Test func noThemeSetIsGhosttysDefault() throws {
        try withHome { home in
            let app = home.appending(path: "Ghostty.app")
            try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
            let got = try #require(GhosttyTheme.load(home: home, xdg: nil, apps: [app]))
            #expect(got.light == TerminalThemes.alabasterAfterglow.light && got.dark == TerminalThemes.alabasterAfterglow.dark)
        }
    }

    @Test func configFileIncludesAreFollowedAndALoopEnds() throws {
        try withHome { home in
            try write("config-file = ?extra\n", config(home))
            try write("background = #010203\nconfig-file = config\n", home.appending(path: ".config/ghostty/extra"))
            #expect(GhosttyTheme.load(home: home, xdg: nil, apps: [])?.dark.background == "010203")
        }
    }

    @Test(arguments: ["#GGGGGG", "red", "#12345", ""])
    func aColorItCantReadIsIgnored(value: String) {
        #expect(GhosttyTheme.hex(value) == nil)
    }

    @Test func anExplicitChoiceStaysWithoutGhostty() {
        var prefs = ThemePreferences()
        prefs.terminalThemeChosen = true
        prefs.terminalThemeName = "Nord"
        #expect(prefs.effectiveTerminalThemeName == "Nord")
    }
}


/// A folder's own light or dark, sidebar rows and dark sidebar (Folder Settings ▸ General).
@MainActor
struct FolderAppearanceTests {
    @Test("A folder's own pick wins; System is the Mac's, whatever Sandshell is set to; none picked is as Sandshell", arguments: [
        (nil, false, true, false), (nil, true, false, true),
        (.light, true, true, false), (.dark, false, false, true),
        (.system, false, true, true), (.system, true, false, false),
    ] as [(AppearanceMode?, Bool, Bool, Bool)])
    func resolves(own: AppearanceMode?, app: Bool, system: Bool, isDark: Bool) {
        #expect(ThemeController.isDark(own, app: app, system: system) == isDark)
    }

    @Test func aFolderSavedBeforeTheyWereItsOwnHasNonePicked() throws {
        let prefs = try JSONDecoder().decode(ThemePreferences.self, from: Data(#"{"terminalThemeName":"Nord"}"#.utf8))
        #expect(prefs.appearance == nil && prefs.sidebarRows == nil && prefs.sidebarStaysDark == nil)
        let theme = ThemeController(prefs: prefs)
        #expect(theme.appearance == AppAppearance.shared.mode && theme.sidebarRows == .current)
        #expect(theme.windowAppearance == nil && theme.colors.isDark == AppAppearance.shared.isDark)
    }

    @Test func picksAreSavedAndReadBack() throws {
        var prefs = ThemePreferences()
        (prefs.appearance, prefs.sidebarRows, prefs.sidebarStaysDark) = (.dark, .compact, true)
        #expect(try JSONDecoder().decode(ThemePreferences.self, from: JSONEncoder().encode(prefs)) == prefs)
    }

    /// One a later Sandshell wrote mustn't lose the rest of the folder's look.
    @Test func aValueItDoesntKnowReadsAsNonePicked() throws {
        let json = #"{"appearance":"sepia","sidebarRows":"huge","sidebarStaysDark":"yes","terminalThemeName":"Nord"}"#
        let prefs = try JSONDecoder().decode(ThemePreferences.self, from: Data(json.utf8))
        #expect(prefs.appearance == nil && prefs.sidebarRows == nil && prefs.sidebarStaysDark == nil)
        #expect(prefs.terminalThemeName == "Nord")
    }

    @Test func twoFoldersAreEachAsPicked() {
        let one = ThemeController(prefs: ThemePreferences()), other = ThemeController(prefs: ThemePreferences())
        var saved: ThemePreferences?
        one.persist = { saved = $0 }
        one.appearance = .dark
        other.appearance = .light
        #expect(one.colors.isDark && one.terminalIsDark && !other.colors.isDark && !other.terminalIsDark)
        #expect(one.windowAppearance?.name == .darkAqua && other.windowAppearance?.name == .aqua)
        #expect(saved?.appearance == .dark)
        one.sidebarRows = .comfortable
        other.sidebarStaysDark = true
        #expect(one.sidebarRows == .comfortable && other.sidebarRows == .current)
        #expect(!one.sidebarStaysDark && other.sidebarStaysDark)
        #expect(DeskColors.of(sidebarHex: "2B3550", dark: other.colors.isDark, staysDark: other.sidebarStaysDark).sidebarIsDark)
    }

    private func window(_ appearance: NSAppearance.Name?) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 300, height: 200), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.appearance = appearance.flatMap(NSAppearance.init(named:))
        return window
    }
    private func isDark(_ appearance: NSAppearance) -> Bool { appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }

    @Test("What a folder's window opens is light or dark as it is, and follows it", arguments: [NSAppearance.Name.darkAqua, .aqua])
    func otherWindowsFollow(name: NSAppearance.Name) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "folder-look-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = WorkspaceController(workspace: Workspace(rootURL: root, containerName: "folder-look"),
                                             store: try WorkspaceStore.shared(root: root))
        let folder = window(name), canvas = window(nil)
        controller.folderWindow = folder
        canvas.takeLook(of: controller)
        #expect(isDark(canvas.effectiveAppearance) == (name == .darkAqua))
        folder.appearance = NSAppearance(named: name == .aqua ? .darkAqua : .aqua)
        #expect(isDark(canvas.effectiveAppearance) == (name != .darkAqua))
        canvas.takeLook(of: nil)
        #expect(isDark(canvas.effectiveAppearance) == isDark(NSApp.effectiveAppearance))
    }

    @Test("A popover is as the window it's in", arguments: [NSAppearance.Name.darkAqua, .aqua])
    func popoversFollow(name: NSAppearance.Name) async throws {
        let folder = window(name)
        folder.orderFront(nil)
        defer { folder.close() }
        let content = NSViewController()
        content.view = NSView(frame: NSRect(x: 0, y: 0, width: 60, height: 40))
        let popover = NSPopover()
        popover.animates = false
        popover.show(content, relativeTo: NSRect(x: 10, y: 10, width: 10, height: 10), of: try #require(folder.contentView), preferredEdge: .minY)
        defer { popover.close() }
        #expect(isDark(content.view.effectiveAppearance) == (name == .darkAqua))
    }

    @Test func aFoldersSidebarHasItsOwnRows() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "folder-rows-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try WorkspaceStore.shared(root: root)
        let controller = WorkspaceController(workspace: Workspace(rootURL: root, containerName: "folder-rows"), store: store)
        let sidebar = SidebarListController(controller: controller)
        sidebar.view.frame = NSRect(x: 0, y: 0, width: 260, height: 600)
        controller.theme.sidebarRows = .comfortable
        #expect(sidebar.density == .comfortable)
        controller.theme.sidebarRows = .oneLine
        #expect(sidebar.density == .oneLine)
        #expect(store.config.theme?.sidebarRows == .oneLine)
    }
}
