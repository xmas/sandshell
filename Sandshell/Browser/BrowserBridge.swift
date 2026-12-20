import Foundation

/// How `sandshell-browser` reaches the app: a sandbox can't connect to the
/// Mac, but it shares the folder, so a command is a file in
/// `.sandshell/browser` and its answer another beside it.
///
/// The folder is the agent's to change, so everything here goes through a
/// descriptor checked to be that very folder: no link in it makes the app
/// read or write anywhere else.
struct BrowserBridge: Sendable {
    struct Request: Codable, Equatable, Sendable {
        var id: UUID
        /// Which session its process says it's for (`SANDSHELL_SESSION`).
        var session: UUID?
        var args: [String]
    }

    struct Reply: Codable, Equatable, Sendable {
        var ok: Bool
        var text: String
        /// A picture it saved, relative to the bridge's folder.
        var file: String?
    }

    struct Problem: Error, Equatable { var message: String }

    /// The workspace's folder.
    let root: URL
    let directory: URL
    static let requestLimit = 1024 * 1024
    static let uploadLimit: Int64 = 512 * 1024 * 1024
    /// A command left longer ago than this (the app wasn't running) is dropped.
    static let staleAfter: TimeInterval = 60

    init(root: URL, directory: URL? = nil) {
        self.root = root
        self.directory = directory ?? WorkspaceState.controlDir(root: root).appending(path: "browser", directoryHint: .isDirectory)
    }

    /// When the folder last changed: a new command, when it moves.
    var modified: Date? {
        (try? FileManager.default.attributesOfItem(atPath: directory.path(percentEncoded: false)))?[.modificationDate] as? Date
    }

    /// Every command waiting, oldest first, taken (removed, so the command
    /// knows the app has it).
    func take(now: Date = .now) -> [Request] {
        guard modified != nil, let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false)),
              names.contains(where: { $0.hasSuffix(".request") }) else { return [] }
        return (try? withFolder(create: false) { folder in
            var taken: [(Request, Date)] = []
            for name in names where name.hasSuffix(".request") && !name.hasPrefix(".") {
                let fd = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                // Only whoever removes it runs it.
                let mine = unlinkat(folder, name, 0) == 0
                guard fd >= 0 else { continue }
                defer { Darwin.close(fd) }
                var info = stat()
                guard mine, fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= Self.requestLimit,
                      let data = try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: Self.requestLimit),
                      let request = try? JSONDecoder().decode(Request.self, from: data) else { continue }
                let left = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
                if now.timeIntervalSince(left) < Self.staleAfter { taken.append((request, left)) }
            }
            return taken.sorted { $0.1 < $1.1 }.map(\.0)
        }) ?? []
    }

    func answer(_ id: UUID, _ reply: Reply) throws {
        try write(JSONEncoder().encode(reply), named: "\(id.uuidString.lowercased()).reply")
    }

    /// Save `data` in the bridge's folder (in `subfolder`); its path there.
    @discardableResult
    func write(_ data: Data, named name: String, in subfolder: String? = nil) throws -> String {
        let name = Self.fileName(name)
        try withFolder(subfolder) { folder in
            let temporary = ".\(UUID().uuidString).tmp"
            let fd = openat(folder, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
            guard fd >= 0 else { throw Problem(message: "Sandshell couldn't write in \(directory.lastPathComponent).") }
            defer { Darwin.close(fd) }
            do { try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: data) } catch {
                unlinkat(folder, temporary, 0)
                throw error
            }
            guard renameat(folder, temporary, folder, name) == 0 else {
                unlinkat(folder, temporary, 0)
                throw Problem(message: "Sandshell couldn't save \(name).")
            }
        }
        return (subfolder.map { $0 + "/" } ?? "") + name
    }

    /// A copy of a file in the folder, for a page to upload. The copy is of
    /// the file that was checked, whatever its path points at afterwards.
    func copyForUpload(_ path: String) throws -> URL {
        let url = path.hasPrefix("/") ? URL(filePath: path) : root.appending(path: path)
        let fd = Darwin.open(url.path(percentEncoded: false), O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Problem(message: "There's no file \(path).") }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw Problem(message: "\(path) isn't a file.") }
        guard let real = Self.path(of: fd), real.hasPrefix(root.realPath + "/") else {
            throw Problem(message: "The browser only uploads files from this folder.")
        }
        guard info.st_size <= Self.uploadLimit else { throw Problem(message: "\(path) is too big to upload.") }
        let staging = URL.temporaryDirectory.appending(path: "sandshell-upload-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let copy = staging.appending(path: Self.fileName(url.lastPathComponent))
        let out = Darwin.open(copy.path(percentEncoded: false), O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard out >= 0 else { throw Problem(message: "Sandshell couldn't copy \(path).") }
        defer { Darwin.close(out) }
        guard fcopyfile(fd, out, nil, copyfile_flags_t(COPYFILE_DATA)) == 0 else { throw Problem(message: "Sandshell couldn't read \(path).") }
        return copy
    }

    /// Pictures and answers nobody will read any more, and copies made to upload.
    func sweep(now: Date = .now) {
        let temporary = URL.temporaryDirectory
        for item in (try? FileManager.default.contentsOfDirectory(at: temporary, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        where ["sandshell-upload-", "sandshell-download-"].contains(where: item.lastPathComponent.hasPrefix) {
            let made = (try? item.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? now
            if now.timeIntervalSince(made) > 86_400 { try? FileManager.default.removeItem(at: item) }
        }
        for (subfolder, suffix) in [(nil, ".reply"), ("shots", ".png")] as [(String?, String)] {
            let place = subfolder.map { directory.appending(path: $0) } ?? directory
            let names = (try? FileManager.default.contentsOfDirectory(atPath: place.path(percentEncoded: false))) ?? []
            guard !names.isEmpty else { continue }
            _ = try? withFolder(subfolder, create: false) { folder in
                for name in names where name.hasSuffix(suffix) {
                    var info = stat()
                    guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                          now.timeIntervalSince1970 - Double(info.st_mtimespec.tv_sec) > 86_400 else { continue }
                    unlinkat(folder, name, 0)
                }
            }
        }
    }

    /// One path component, safe to make: no slashes, not hidden, not too long.
    static func fileName(_ name: String) -> String {
        var name = String(name.map { "/:\\\0".contains($0) || $0.isNewline ? "-" : $0 }.suffix(120))
        while name.hasPrefix(".") { name.removeFirst() }
        return name.isEmpty ? "file" : name
    }

    /// The bridge's folder (or one in it), open and checked to be where it
    /// should: a link anywhere on the way leads somewhere else.
    private func withFolder<T>(_ subfolder: String? = nil, create: Bool = true, _ body: (Int32) throws -> T) throws -> T {
        let parts = directory.standardizedFileURL.plainPath.dropFirst(root.standardizedFileURL.plainPath.count)
        let wanted = root.realPath + parts + (subfolder.map { "/" + $0 } ?? "")
        if create { try FileManager.default.createDirectory(atPath: wanted, withIntermediateDirectories: true) }
        let fd = Darwin.open(wanted, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Problem(message: "Sandshell can't open \(wanted.tildeAbbreviated).") }
        defer { Darwin.close(fd) }
        guard Self.path(of: fd) == wanted else { throw Problem(message: "\(wanted.tildeAbbreviated) isn't a plain folder.") }
        return try body(fd)
    }

    private static func path(of fd: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &buffer) == 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }
}
