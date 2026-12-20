import Foundation

/// What the Open palette (⌘O, ⌥⌘N) lists as you type, and what opening a row
/// does. One box for every way in: a folder's name finds the folders opened
/// before; a path (`~/…`, `/…`) finds any folder on disk, completed with ⇥.
/// A folder never opened opens on defaults, no wizard (⌘↩ sets it up first).
enum OpenPalette {
    /// One line in the palette.
    enum Row: Equatable, Identifiable {
        /// A folder Sandshell has opened before.
        case known(RootProfile)
        /// A folder on disk Sandshell hasn't opened (its standardized path).
        case new(path: String)
        /// Choose a folder with the Open panel.
        case choose

        var id: String {
            switch self {
            case .known(let p): "known:" + p.path
            case .new(let path): "new:" + path
            case .choose: "choose"
            }
        }

        /// The folder it opens (nil: Choose…).
        var path: String? {
            switch self {
            case .known(let p): p.path
            case .new(let path): path
            case .choose: nil
            }
        }

        var isNew: Bool { if case .new = self { true } else { false } }
    }

    /// How a row is opened.
    enum Intent: Equatable {
        /// ↩: as it is (a new folder on defaults).
        case open
        /// ⌥↩: a chat in its other place (on this Mac / in a sandbox); a new folder starts there.
        case otherRunner
        /// ⌘↩: a new folder through the setup wizard first.
        case customize
    }

    /// The most folders a typed path lists.
    static let pathLimit = 8

    /// Whether `query` is a path rather than a name.
    static func isPath(_ query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespaces)
        return q.hasPrefix("/") || q.hasPrefix("~")
    }

    /// `query` as an absolute path (`~` is `home`).
    static func expand(_ query: String, home: String) -> String {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard q.hasPrefix("~") else { return q }
        let rest = q.dropFirst()
        guard rest.isEmpty || rest.hasPrefix("/") else { return q }   // ~user isn't ours to guess
        return (home.hasSuffix("/") ? String(home.dropLast()) : home) + rest
    }

    /// The folders a typed path names: the folder itself when it is one, then
    /// the folders beside it (or, after a "/", in it) whose names begin with
    /// what's typed, case-insensitively; hidden ones only once a "." is typed.
    /// `folders(dir)`: the names of `dir`'s subfolders, nil when it isn't a folder.
    static func completions(for path: String, limit: Int = pathLimit, folders: (String) -> [String]?) -> [String] {
        guard path.hasPrefix("/") else { return [] }
        let trimmed = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        var out: [String] = []
        let dir: String, prefix: String
        if path.hasSuffix("/") {
            dir = trimmed
            prefix = ""
            if folders(trimmed) != nil { out.append(trimmed) }
        } else {
            dir = (trimmed as NSString).deletingLastPathComponent
            prefix = (trimmed as NSString).lastPathComponent
            // The folder typed, spelled as it is on disk (a Mac's disk ignores
            // case: "~/code" is ~/Code, listed once).
            let siblings = folders(dir) ?? []
            if let exact = siblings.first(where: { $0 == prefix })
                ?? siblings.first(where: { $0.compare(prefix, options: [.caseInsensitive]) == .orderedSame }) {
                out.append((dir == "/" ? "" : dir) + "/" + exact)
            } else if folders(trimmed) != nil {
                out.append(trimmed)
            }
        }
        let names = (folders(dir) ?? [])
            .filter { prefix.hasPrefix(".") || !$0.hasPrefix(".") }
            .filter { prefix.isEmpty || $0.range(of: prefix, options: [.caseInsensitive, .anchored, .diacriticInsensitive]) != nil }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        for name in names {
            let full = (dir == "/" ? "" : dir) + "/" + name
            if !out.contains(full) { out.append(full) }
            if out.count >= limit { break }
        }
        return Array(out.prefix(limit))
    }

    /// The palette's rows for `query`: a path's folders (opened before or not),
    /// or the opened folders matching a name; Choose… last, always.
    static func rows(query: String, roots: [RootProfile], home: String,
                     folders: (String) -> [String]? = OpenPalette.subfolders) -> [Row] {
        guard isPath(query) else {
            return OpenFoldersView.filter(roots, query: query).map(Row.known) + [.choose]
        }
        let byPath = Dictionary(roots.map { (RootFolderStore.standardize($0.path), $0) }, uniquingKeysWith: { a, _ in a })
        let found = completions(for: expand(query, home: home), folders: folders).map { path -> Row in
            let key = RootFolderStore.standardize(path)
            return byPath[key].map(Row.known) ?? .new(path: key)
        }
        return found + [.choose]
    }

    /// ⇥ on `row`: the query that goes on into it ("~/Code/sandshell/").
    static func completion(for row: Row) -> String? {
        guard let path = row.path else { return nil }
        return path.tildeAbbreviated + (path.hasSuffix("/") ? "" : "/")
    }

    /// The names of `dir`'s subfolders (nil: it isn't a folder).
    static func subfolders(_ dir: String) -> [String]? {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else { return nil }
        let url = URL(filePath: dir, directoryHint: .isDirectory)
        let items = (try? FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey], options: [])) ?? []
        return items.compactMap { item in
            let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
            guard values?.isDirectory == true, values?.isPackage != true else { return nil }
            return item.lastPathComponent
        }
    }

    /// Where a folder opened for the first time runs its agents: in a sandbox
    /// when this Mac has sbx, else on this Mac.
    static func defaultRunner(hasSbx: Bool = FileManager.default.isExecutableFile(atPath: PathFixer.sbxPath())) -> AgentRunner {
        hasSbx ? .sandbox : .mac
    }
}
