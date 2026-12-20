import Foundation

/// One browser of a chat's, as saved: a child of its chat, like a canvas.
struct BrowserRecord: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    /// The chat it belongs to; nil for a command from no known session.
    var session: UUID?
    var url: URL?
    var title = ""
    var usedAt = Date.now
    /// Which of its chat's it was when it opened ("Browser 2"): its name until
    /// it has a page. (Nil: the first.)
    var number: Int?

    /// What it's called: its page, else its number. (Two on one page are told
    /// apart where they're listed: `[String].numbered`.)
    var name: String {
        if !title.isEmpty { return title.oneLine }
        if let url { return BrowserAddress.display(url) }
        return (number ?? 1) > 1 ? "Browser \(number ?? 1)" : "Browser"
    }
}

/// A browser as the sidebar lists it under its chat.
struct BrowserSummary: Equatable, Sendable, Identifiable {
    let id: UUID
    let title: String
    /// Its site ("localhost:3000").
    let address: String
    let usedAt: Date
    /// An agent is using it now.
    var isWorking = false
    /// It's asking you whether agents may use it.
    var isAsking = false

    /// As its chat keeps it among what's open beside it.
    var ref: CanvasRef { CanvasRef(browser: id) }
}

/// A folder's browsers: which are open, whose cookies they share, and whether
/// agents may use them. Kept with the app and never in the folder: what a
/// sandbox can write, it could allow itself.
struct BrowserProfile: Codable, Equatable, Sendable {
    var root: String
    /// The folder's own cookies and sign-ins (`WKWebsiteDataStore(forIdentifier:)`).
    var dataStore = UUID()
    /// Agents in this folder have full control of its browsers.
    var agentsAllowed = false
    var browsers: [BrowserRecord] = []

    /// (A debug run's are its own: its chats are.)
    static var directory: URL {
        URL.applicationSupportDirectory.appending(path: "Sandshell/Browsers" + (DebugProfile.isActive ? DebugProfile.sandboxSuffix : ""), directoryHint: .isDirectory)
    }

    private struct Index: Codable { var profiles: [BrowserProfile] = [] }
    private static func file(in directory: URL) -> URL { directory.appending(path: "browsers.json") }

    static func load(root: URL, in directory: URL = directory) -> BrowserProfile {
        let path = root.realPath
        return read(directory).profiles.first { $0.root == path } ?? BrowserProfile(root: path)
    }

    func save(in directory: URL = directory) throws {
        var index = Self.read(directory)
        index.profiles.removeAll { $0.root == root }
        index.profiles.append(self)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(index).write(to: Self.file(in: directory), options: .atomic)
    }

    private static func read(_ directory: URL) -> Index {
        (try? Data(contentsOf: file(in: directory))).flatMap { try? JSONDecoder().decode(Index.self, from: $0) } ?? Index()
    }
}
