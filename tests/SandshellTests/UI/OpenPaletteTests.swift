import Foundation
import Testing
@testable import Sandshell

/// The Open palette (UI/OpenFolders/OpenPalette.swift): what it lists for a
/// name or a path, ⇥, and where a new folder runs.
struct OpenPaletteTests {
    private func root(_ path: String) -> RootProfile {
        RootProfile(path: path, icon: "folder.fill", colorHex: "3b82f6", sidebarHex: "1e293b")
    }

    /// A pretend disk: each folder's subfolders.
    private let disk: [String: [String]] = [
        "/": ["Users"],
        "/Users": ["me"],
        "/Users/me": ["Code", "Documents", ".config", "code-notes"],
        "/Users/me/Code": ["sandshell", "sbx-ui", "Agate"],
        "/Users/me/Code/sandshell": [], "/Users/me/Code/sbx-ui": [], "/Users/me/Code/Agate": [],
        "/Users/me/Documents": [], "/Users/me/.config": [], "/Users/me/code-notes": [],
    ]
    private func folders(_ dir: String) -> [String]? { disk[dir] }

    // MARK: Names and paths

    @Test(arguments: ["~", "~/Code", "/Users", " /tmp"])
    func aQueryStartingWithSlashOrTildeIsAPath(query: String) {
        #expect(OpenPalette.isPath(query))
    }

    @Test(arguments: ["", "sandshell", "Code/x", "a~b"])
    func anythingElseIsAName(query: String) {
        #expect(!OpenPalette.isPath(query))
    }

    @Test func tildeIsHome() {
        #expect(OpenPalette.expand("~/Code", home: "/Users/me") == "/Users/me/Code")
        #expect(OpenPalette.expand("~", home: "/Users/me/") == "/Users/me")
        #expect(OpenPalette.expand("~bob/x", home: "/Users/me") == "~bob/x", "another user's home isn't guessed")
    }

    // MARK: Completions

    @Test func afterASlashItListsTheFolderThenWhatsInIt() {
        #expect(OpenPalette.completions(for: "/Users/me/Code/", folders: folders)
                == ["/Users/me/Code", "/Users/me/Code/Agate", "/Users/me/Code/sandshell", "/Users/me/Code/sbx-ui"])
    }

    @Test func aPartNameListsTheFoldersBesideItThatBeginSo() {
        #expect(OpenPalette.completions(for: "/Users/me/Code/s", folders: folders)
                == ["/Users/me/Code/sandshell", "/Users/me/Code/sbx-ui"])
    }

    @Test func itMatchesWithoutCaseAndPutsAnExactFolderFirst() {
        #expect(OpenPalette.completions(for: "/Users/me/code", folders: folders) == ["/Users/me/Code", "/Users/me/code-notes"])
    }

    /// A Mac's disk ignores case: "code" is the folder Code, listed once, as it's spelled.
    @Test func aFolderTypedInAnotherCaseIsListedOnceAsItsSpelled() {
        let caseless: (String) -> [String]? = { dir in
            dir.lowercased() == "/users/me/code" ? [] : self.disk[dir]
        }
        #expect(OpenPalette.completions(for: "/Users/me/code", folders: caseless) == ["/Users/me/Code", "/Users/me/code-notes"])
    }

    @Test func hiddenFoldersOnlyOnceADotIsTyped() {
        #expect(!OpenPalette.completions(for: "/Users/me/", folders: folders).contains("/Users/me/.config"))
        #expect(OpenPalette.completions(for: "/Users/me/.c", folders: folders) == ["/Users/me/.config"])
    }

    @Test func atTheRootItsChildrenHaveOneSlash() {
        #expect(OpenPalette.completions(for: "/U", folders: folders) == ["/Users"])
    }

    @Test func itListsAtMostTheLimit() {
        let many = Dictionary(uniqueKeysWithValues: [("/d", (1...20).map { "f\($0)" })] + (1...20).map { ("/d/f\($0)", [String]()) })
        #expect(OpenPalette.completions(for: "/d/f", folders: { many[$0] }).count == OpenPalette.pathLimit)
    }

    @Test func nowhereListsNothing() {
        #expect(OpenPalette.completions(for: "/Nope/x", folders: folders).isEmpty)
    }

    // MARK: Rows

    @Test func aNameListsTheFoldersOpenedBeforeThenChoose() {
        let roots = [root("/Users/me/Code/sandshell"), root("/Users/me/Notes")]
        #expect(OpenPalette.rows(query: "sand", roots: roots, home: "/Users/me", folders: folders)
                == [.known(roots[0]), .choose])
        #expect(OpenPalette.rows(query: "", roots: roots, home: "/Users/me", folders: folders)
                == [.known(roots[0]), .known(roots[1]), .choose], "a blank query: every folder, then Choose…")
    }

    @Test func aPathListsFoldersOnDiskKnownOrNew() {
        let sandshell = root("/Users/me/Code/sandshell")
        #expect(OpenPalette.rows(query: "~/Code/s", roots: [sandshell], home: "/Users/me", folders: folders)
                == [.known(sandshell), .new(path: "/Users/me/Code/sbx-ui"), .choose])
    }

    @Test func nothingMatchingStillOffersChoose() {
        #expect(OpenPalette.rows(query: "zebra", roots: [], home: "/Users/me", folders: folders) == [.choose])
    }

    @Test func rowsSayWhatTheyOpen() {
        #expect(OpenPalette.Row.new(path: "/a/b").path == "/a/b")
        #expect(OpenPalette.Row.new(path: "/a/b").isNew)
        #expect(OpenPalette.Row.choose.path == nil)
        #expect(Set([OpenPalette.Row.new(path: "/a"), .known(root("/a")), .choose].map(\.id)).count == 3)
    }

    // MARK: ⇥

    @Test func tabGoesOnIntoTheFolder() {
        let home = NSHomeDirectory()
        #expect(OpenPalette.completion(for: .new(path: home + "/Code")) == "~/Code/")
        #expect(OpenPalette.completion(for: .new(path: "/opt/tools")) == "/opt/tools/")
        #expect(OpenPalette.completion(for: .choose) == nil)
    }

    // MARK: Runner

    @Test func aNewFolderRunsInASandboxOnlyWithSbx() {
        #expect(OpenPalette.defaultRunner(hasSbx: true) == .sandbox)
        #expect(OpenPalette.defaultRunner(hasSbx: false) == .mac)
        #expect(AgentRunner.mac.other == .sandbox && AgentRunner.sandbox.other == .mac)
    }

    /// The palette reads each folder's runner from its config.json alone.
    @Test func peekingAFoldersRunner() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "palette-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(WorkspaceConfig.peekRunner(root: dir) == .sandbox, "no config yet")
        let url = WorkspaceConfig.url(root: dir)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"policy":{"selections":[]},"runner":"mac"}"#.utf8).write(to: url)
        #expect(WorkspaceConfig.peekRunner(root: dir) == .mac)
        try Data("not json".utf8).write(to: url)
        #expect(WorkspaceConfig.peekRunner(root: dir) == .sandbox)
    }

    /// The real disk: a temp folder's subfolders, and a file isn't a folder.
    @Test func subfoldersOnDisk() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "palette-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir.appending(path: "b"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dir.appending(path: "a"), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: dir.appending(path: "file.txt").path(percentEncoded: false), contents: Data())
        let path = dir.path(percentEncoded: false)
        #expect(OpenPalette.subfolders(path)?.sorted() == ["a", "b"])
        #expect(OpenPalette.subfolders(dir.appending(path: "file.txt").path(percentEncoded: false)) == nil)
    }
}
