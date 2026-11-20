import Foundation
import Testing
@testable import Sandshell

/// `SetupWizardView.plainPath(_:)` (UI/Setup/SetupWizardView.swift): the folder
/// path the wizard shows, checks and registers — without the trailing "/" a
/// directory URL's `path(percentEncoded:)` keeps.
struct SetupWizardViewTests {
    @Test(arguments: [
        ("/Users/x/Sandshell/", "/Users/x/Sandshell"),
        ("/Users/x/My Work/", "/Users/x/My Work"),
        ("/Users/x/notes.txt", "/Users/x/notes.txt"),
    ])
    func aDirectoryLosesItsTrailingSlash(path: String, expected: String) {
        #expect(SetupWizardView.plainPath(URL(filePath: path)) == expected)
    }

    @Test(.tags(.edgeCase))
    func theRootStaysASlash() {
        #expect(SetupWizardView.plainPath(URL(filePath: "/", directoryHint: .isDirectory)) == "/")
    }

    /// `defaultRoot` and the folder panel give directory URLs; their path is
    /// the folder's own, as written (nothing resolved, escaped or decoded).
    @Test(.tags(.fileSystem))
    func aFolderOnDiskKeepsItsPath() throws {
        let folder = URL.temporaryDirectory.appending(path: "setup-wizard-\(UUID().uuidString)/Ünïcode %20 folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        let path = folder.path(percentEncoded: false)
        let url = URL(filePath: path, directoryHint: .checkFileSystem)
        #expect(url.hasDirectoryPath)
        #expect(SetupWizardView.plainPath(url) == path)
    }
}

/// The setup sheet's lines: what the sandbox sees, and its kits, each in a line.
@MainActor
struct SetupSummaryTests {
    private let home = URL(filePath: "/Users/me", directoryHint: .isDirectory)

    @Test func justTheFolderAndTheAgentsSettings() {
        #expect(SetupWizardView.mountSummary(MountPolicy(selections: []), home: home)
                == "This folder · your agents’ settings")
    }

    @Test func addedFoldersSayWhenTheyreReadOnly() {
        let policy = MountPolicy(selections: [
            MountSpec(path: URL(filePath: NSHomeDirectory() + "/Documents", directoryHint: .isDirectory), readonly: true),
            MountSpec(path: URL(filePath: "/srv/data", directoryHint: .isDirectory), readonly: false),
        ])
        #expect(SetupWizardView.mountSummary(policy, home: home)
                == "This folder · ~/Documents (read-only) · /srv/data · your agents’ settings")
    }

    @Test func manyFoldersAreCounted() {
        let policy = MountPolicy(selections: (1...5).map { MountSpec(path: URL(filePath: "/srv/d\($0)"), readonly: false) })
        #expect(SetupWizardView.mountSummary(policy, home: home) == "This folder · /srv/d1 · /srv/d2 · +3 more · your agents’ settings")
    }

    @Test func kitsByName() {
        let registry = [KitRef(ref: "docker.io/sbx/git-ssh-sign:latest", displayName: "Git signing"),
                        KitRef(ref: "/Users/me/kits/berg", displayName: nil)]
        #expect(SetupWizardView.kitSummary([], registry: registry) == "None")
        #expect(SetupWizardView.kitSummary(["docker.io/sbx/git-ssh-sign:latest"], registry: registry) == "Git signing")
        let four = (1...4).map { KitRef(ref: "r\($0)", displayName: "K\($0)") }
        #expect(SetupWizardView.kitSummary(four.map(\.ref), registry: four) == "K1 · K2 · K3 · +1 more")
    }
}
