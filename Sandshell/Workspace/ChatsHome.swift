import Foundation

/// The Chats window: chats not tied to a folder you opened. It's a workspace
/// like any other, rooted at an app-owned folder (its session list, config,
/// notifications and boards in that root's `.sandshell`), whose agents always
/// run on this Mac — but each chat works in a folder of its own: a scratch
/// folder made for it (`~/Sandshell/Chats/<date time>`), or any folder.
/// It isn't one of "your folders": not in recents, the Open palette or the
/// folder list.
enum ChatsHome {
    /// The Chats window's root (where its `.sandshell` lives).
    static var root: URL {
        URL.applicationSupportDirectory.appending(path: "Sandshell/Chats", directoryHint: .isDirectory)
    }

    /// Where chats started without a folder get theirs.
    static var scratchRoot: URL {
        URL.homeDirectory.appending(path: "Sandshell/Chats", directoryHint: .isDirectory)
    }

    /// Whether `path` is the Chats window's root.
    static func isChats(_ path: String, root: URL = root) -> Bool {
        RootFolderStore.standardize(path) == RootFolderStore.standardize(root.path(percentEncoded: false))
    }

    static func isChats(_ url: URL) -> Bool { isChats(url.path(percentEncoded: false)) }

    /// The Chats window's look in the sidebar and title.
    static var profile: RootProfile {
        RootProfile(path: RootFolderStore.standardize(root.path(percentEncoded: false)),
                    icon: "bubble.left.and.bubble.right.fill", colorHex: "E39A3B",
                    sidebarHex: RootProfile.sidebarTone(forIcon: "E39A3B"))
    }

    /// A scratch folder's name: when its chat began, to the minute.
    static func scratchName(at date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        return String(format: "%04d-%02d-%02d %02d%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0)
    }

    /// Make a new chat's scratch folder in `scratchRoot` (another chat that
    /// minute gets " 2", " 3"…). Nil if it can't be made.
    static func makeScratchFolder(at date: Date = .now, in scratchRoot: URL = scratchRoot) -> URL? {
        let fm = FileManager.default
        guard (try? fm.createDirectory(at: scratchRoot, withIntermediateDirectories: true)) != nil else { return nil }
        let base = scratchName(at: date)
        for n in 1...999 {
            let name = n == 1 ? base : "\(base) \(n)"
            let url = scratchRoot.appending(path: name, directoryHint: .isDirectory)
            // Not createDirectory(withIntermediateDirectories: true): it succeeds on one that's there.
            if (try? fm.createDirectory(at: url, withIntermediateDirectories: false)) != nil { return url }
        }
        return nil
    }

    /// Whether `path` is a scratch folder (one directly in `scratchRoot`).
    static func isScratch(_ path: String, scratchRoot: URL = scratchRoot) -> Bool {
        let parent = (RootFolderStore.standardize(path) as NSString).deletingLastPathComponent
        return parent == RootFolderStore.standardize(scratchRoot.path(percentEncoded: false))
    }

    /// Remove a chat's scratch folder if nothing was made in it (Finder's
    /// .DS_Store aside). Folders you chose are never touched.
    @discardableResult
    static func removeIfEmpty(_ path: String, scratchRoot: URL = scratchRoot) -> Bool {
        guard isScratch(path, scratchRoot: scratchRoot) else { return false }
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(atPath: path),
              items.allSatisfy({ $0 == ".DS_Store" }) else { return false }
        return (try? fm.removeItem(atPath: path)) != nil
    }
}
