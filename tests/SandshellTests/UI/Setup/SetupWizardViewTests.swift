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

/// The Welcome's sbx card (`SbxSetup`, `SbxSetupModel`): what it says and
/// offers, and the script that installs sbx and signs in, run against a
/// pretend `brew` and `sbx`.
@MainActor struct SbxSetupTests {
    @Test(arguments: [
        (#"{"checks":[{"id":"daemon","status":"pass"},{"id":"auth","status":"pass"}]}"#, true),
        (#"{"checks":[{"id":"docker-auth","status":"FAILED"}]}"#, false),
        (#"{"checks":[{"id":"authentication","status":"warn"}]}"#, nil),
        (#"{"checks":[{"id":"ssh-auth","status":"fail"}]}"#, nil),
        (#"{"checks":[{"id":"daemon","status":"fail"}]}"#, nil),
        (#"{"checks":[{"id":"auth","status":"pass"},{"id":"login","status":"fail"}]}"#, nil),
        // sbx 0.57's own, signed in.
        (#"{"version":"1.1","checks":[{"id":"ssh-client-config","status":"pass"},{"id":"authentication","name":"Authentication","status":"pass","message":"authenticated","detail":"","hint":""}],"summary":{"pass":2}}"#, true),
        ("unknown flag: --json", nil), ("", nil),
    ] as [(String, Bool?)])
    func signInIsReadOnlyFromAPlainAnswer(diagnosis: String, isSignedIn: Bool?) {
        #expect(SbxSetup.isSignedIn(diagnosis: diagnosis) == isSignedIn)
    }

    @Test func notKnowingIsNotSignedOut() {
        #expect(SbxSetup(hasSbx: true, hasHomebrew: true, isSignedIn: nil) == .installed(isSignedIn: nil))
        #expect(SbxSetup(hasSbx: true, hasHomebrew: true, isSignedIn: false) == .signedOut)
        #expect(SbxSetup(hasSbx: false, hasHomebrew: false, isSignedIn: nil) == .missing(hasHomebrew: false))
    }

    @Test func theCardOffersTheNextStep() {
        #expect(SbxSetupModel(state: .missing(hasHomebrew: false)).button == "Install sbx…")
        #expect(SbxSetupModel(state: .signedOut).button == "Sign In to Docker…")
        #expect(SbxSetupModel(state: .installed(isSignedIn: nil)).button == "Set Up a Sandbox…")
        #expect(SbxSetupModel(state: .installed(isSignedIn: nil)).isReady)
        #expect(!SbxSetupModel(state: .signedOut).isReady)
        #expect(!SbxSetupModel(state: .installed(isSignedIn: true), isRunning: true).isReady)
    }

    /// `brew`: whether installing works (it makes an `sbx`); `login`, `policy`:
    /// their exit status. Nil `brew`: sbx is there already.
    @Test(arguments: [
        (true, 0, 0, "done", ["brew install --cask docker/tap/sbx", "sbx login", "sbx policy init balanced"]),
        (true, 0, 1, "done", ["brew install --cask docker/tap/sbx", "sbx login", "sbx policy init balanced"]),
        (true, 1, 0, "failed", ["brew install --cask docker/tap/sbx", "sbx login"]),
        (false, 0, 0, "failed", ["brew install --cask docker/tap/sbx"]),
        (nil, 0, 0, "done", ["sbx login", "sbx policy init balanced"]),
    ] as [(Bool?, Int, Int, String, [String])])
    func theScriptInstallsSignsInAndStopsWhereItFails(brew: Bool?, login: Int, policy: Int, says: String, ran: [String]) async throws {
        let dir = URL.temporaryDirectory.appending(path: "sbx setup \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func path(_ name: String) -> String { dir.appending(path: name).path(percentEncoded: false) }
        func write(_ name: String, _ text: String) throws {
            try text.write(toFile: path(name), atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path(name))
        }
        try write("pretend", """
        #!/bin/bash
        echo "sbx $*" >> "$RAN"
        [ "$1" = login ] && exit \(login)
        exit \(policy)
        """)
        // The real brew is never reached: this one is first on PATH.
        try write("brew", """
        #!/bin/bash
        echo "brew $*" >> "$RAN"
        \(brew == true ? #"cp "$HERE/pretend" "$HERE/sbx""# : "exit 1")
        """)
        try write("setup", SbxSetup.script(sbx: brew == nil ? path("pretend") : nil, done: URL(filePath: path("done"))))

        let process = Process()
        process.executableURL = URL(filePath: "/bin/bash")
        process.arguments = [path("setup")]
        process.environment = ["PATH": "\(dir.path(percentEncoded: false)):/usr/bin:/bin", "HOME": dir.path(percentEncoded: false),
                               "SHELL": "/usr/bin/true", "RAN": path("ran"), "HERE": dir.path(percentEncoded: false)]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
            process.terminationHandler = { _ in done.resume() }
            do { try process.run() } catch { done.resume(throwing: error) }
        }
        #expect(try String(contentsOfFile: path("done"), encoding: .utf8) == says)
        #expect(try String(contentsOfFile: path("ran"), encoding: .utf8).split(separator: "\n").map(String.init) == ran)
    }
}
// TEMP-LOOK
import SwiftUI
@MainActor struct TempLookTests {
    @Test func look() async throws {
        let out = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../../../.sandshell/look").standardizedFileURL
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let states: [(String, SbxSetupModel)] = [
            ("nobrew", .init(state: .missing(hasHomebrew: false))), ("running", .init(state: .missing(hasHomebrew: true), isRunning: true)),
            ("signedout", .init(state: .signedOut)), ("ready", .init(state: .installed(isSignedIn: true)))]
        for (name, sbx) in states {
            let host = NSHostingView(rootView: WelcomeView(sbx: sbx, onStartChatting: {}, onChatInFolder: { false }, onSetUpSandboxes: {}, onSbxGuide: {}, onDismiss: {}))
            let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -6000, y: 0), size: host.fittingSize), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = host
            window.orderFrontRegardless()
            defer { window.orderOut(nil); window.close() }
            try await Task.sleep(for: .milliseconds(400))
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try #require(rep.representation(using: .png, properties: [:])).write(to: out.appending(path: "ocean-\(name).png"))
        }
    }
}
