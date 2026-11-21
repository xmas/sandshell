import Foundation
import Testing
@testable import Sandshell

/// The Chats window's home (Workspace/ChatsHome.swift): each chat's scratch
/// folder, made, told apart and tidied away — all in temp folders.
struct ChatsHomeTests {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(path: "chats-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()

    private var at1432: Date { calendar.date(from: DateComponents(year: 2026, month: 11, day: 21, hour: 14, minute: 32))! }

    @Test func aScratchFolderIsNamedForWhenItsChatBegan() {
        #expect(ChatsHome.scratchName(at: at1432, calendar: calendar) == "2026-11-21 1432")
    }

    @Test func twoChatsInAMinuteGetTwoFolders() throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let name = ChatsHome.scratchName(at: at1432)
        let a = try #require(ChatsHome.makeScratchFolder(at: at1432, in: root))
        let b = try #require(ChatsHome.makeScratchFolder(at: at1432, in: root))
        #expect(a.lastPathComponent == name)
        #expect(b.lastPathComponent == name + " 2")
        #expect(FileManager.default.fileExists(atPath: b.path(percentEncoded: false)))
    }

    @Test func onlyFoldersDirectlyInTheScratchRootAreScratch() throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.path(percentEncoded: false)
        #expect(ChatsHome.isScratch(path + "/2026-11-21 1432", scratchRoot: root))
        #expect(!ChatsHome.isScratch(path + "/2026-11-21 1432/sub", scratchRoot: root))
        #expect(!ChatsHome.isScratch("/Users/me/Code/app", scratchRoot: root))
    }

    @Test func anEmptyScratchFolderGoesWithItsChat() throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let empty = try #require(ChatsHome.makeScratchFolder(at: at1432, in: root)).path(percentEncoded: false)
        FileManager.default.createFile(atPath: empty + "/.DS_Store", contents: Data())
        #expect(ChatsHome.removeIfEmpty(empty, scratchRoot: root), "Finder's .DS_Store doesn't count")
        #expect(!FileManager.default.fileExists(atPath: empty))
    }

    @Test func oneWithWorkInItStays() throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let used = try #require(ChatsHome.makeScratchFolder(at: at1432, in: root)).path(percentEncoded: false)
        FileManager.default.createFile(atPath: used + "/notes.md", contents: Data("hi".utf8))
        #expect(!ChatsHome.removeIfEmpty(used, scratchRoot: root))
        #expect(FileManager.default.fileExists(atPath: used + "/notes.md"))
    }

    @Test func aFolderYouChoseIsNeverRemoved() throws {
        let root = try tempDir(), yours = try tempDir()
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: yours) }
        #expect(!ChatsHome.removeIfEmpty(yours.path(percentEncoded: false), scratchRoot: root))
        #expect(FileManager.default.fileExists(atPath: yours.path(percentEncoded: false)))
    }

    @Test func theChatsRootIsKnownByItsPath() {
        let root = URL(filePath: "/Users/me/Library/Application Support/Sandshell/Chats", directoryHint: .isDirectory)
        #expect(ChatsHome.isChats("/Users/me/Library/Application Support/Sandshell/Chats/", root: root))
        #expect(!ChatsHome.isChats("/Users/me/Code/app", root: root))
    }

    /// It isn't one of your folders: never registered, so never in recents or the Open palette.
    @Test func theChatsWindowIsntRegisteredAsAFolder() {
        let suite = "chats-home-\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        RootFolderStore.$suiteName.withValue(suite) {
            RootFolderStore.touch(ChatsHome.root.path(percentEncoded: false))
            RootFolderStore.upsert(ChatsHome.profile)
            #expect(RootFolderStore.all.isEmpty)
            #expect(RootFolderStore.profile(for: ChatsHome.root.path(percentEncoded: false)) == ChatsHome.profile)
        }
    }
}
